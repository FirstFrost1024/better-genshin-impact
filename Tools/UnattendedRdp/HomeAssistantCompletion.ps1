# HA REST services are fixed, authenticated, and use DPAPI-protected local configuration.
function Get-HomeAssistantConfiguration {
    $path = Join-Path $PSScriptRoot 'home-assistant.local.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $config = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($config.simulate -isnot [bool] -or -not $config.url -or -not $config.token) { throw 'HA 配置不完整' }
    Add-Type -AssemblyName System.Security
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($config.token), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    [pscustomobject]@{ Url = $config.url.TrimEnd('/'); Token = [Text.Encoding]::UTF8.GetString($bytes); Simulate = [bool]$config.simulate; AllowControllerShutdown = ($config.allow_controller_shutdown -is [bool] -and $config.allow_controller_shutdown) }
}

function Invoke-BgiHomeAssistant($Config, [string]$Service, $Data) {
    $headers = @{ Authorization = 'Bearer ' + $Config.Token }
    $uri = $Config.Url + '/api/services/bgi_power/' + $Service + '?return_response'
    # Windows PowerShell 5.1 can decode JSON without an explicit charset as Latin-1.
    $raw = Invoke-WebRequest -UseBasicParsing -Uri $uri -Method Post -Headers $headers -TimeoutSec 35 -MaximumRedirection 0 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($Data | ConvertTo-Json -Depth 15 -Compress)))
    $response = [Text.Encoding]::UTF8.GetString($raw.RawContentStream.ToArray()) | ConvertFrom-Json
    if ($null -eq $response.service_response) { throw 'HA 未返回服务结果' }
    $response.service_response
}

# 排除当前控制器和专用连接任务。其他批次、工作进程和临近触发均阻止收尾。
function Get-BgiCompletionSafety($Session, [string]$BatchName, [switch]$LoggedOff, [switch]$AllowControllerShutdown) {
    $currentTask = switch ($BatchName) { 'Morning' { 'BetterGI-每日早进行' }; 'Evening' { 'BetterGI-每日晚进行' }; 'Test' { 'BetterGI-一次测试-便携轴承' }; default { '' } }
    $tasks = @(Get-ScheduledTask -TaskName 'BetterGI-*' -ErrorAction Stop)
    $pending = @($tasks | Where-Object { $_.TaskName -notin @($currentTask, 'BetterGI-RDP-Connect', 'BetterGI-HA-Agent') -and $_.State -in 'Running','Queued' })
    $controllers = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match '(?i)Invoke-RdpSchedule\.ps1' })
    $sessions = @([BgiRdpSessions]::GetSessions())
    $matched = @($sessions | Where-Object { $Session -and $_.Id -eq $Session.Id })
    $identity = if ($LoggedOff) { $matched.Count -eq 0 } else { $matched.Count -eq 1 -and $matched[0].Account -ieq $workerAccount -and $Session.Protocol -eq 2 -and $matched[0].State -in 0,4 }
    $others = @($sessions | Where-Object {
        (-not $Session -or $_.Id -ne $Session.Id) -and
        -not ($AllowControllerShutdown -and $_.Account -ieq "$env:COMPUTERNAME\jerry") -and
        -not ($_.Account -ieq $workerAccount -and $_.State -eq 4)
    })
    @{
        queue_clear = ($pending.Count -eq 0 -and $controllers.Count -eq 0)
        bgi_closed = (@(Get-Process BetterGI -ErrorAction SilentlyContinue).Count -eq 0)
        session_verified = [bool]$identity
        other_users_clear = ($others.Count -eq 0)
    }
}

# 只在完整工作任务退出后进入。失败时保留原会话及供电，并发送现有 QQ 提醒。
function Complete-HomeAssistantBatch([string]$RunId, [string]$BatchName, [datetime]$StartedAt, $Session, [switch]$Failed) {
    $resultPath = Join-Path $PSScriptRoot ('result-' + $RunId + '.json')
    $stoppedConnect = $false
    $loggedOff = $false
    try {
        $config = Get-HomeAssistantConfiguration
        if (-not $config) { Write-RunLog '未配置 HA 联动，保持原会话及供电。'; return }
        $now = Get-Date
        $data = @{ run_id=$RunId; batch=$BatchName; started_at=$StartedAt.ToUniversalTime().ToString('o'); ended_at=$now.ToUniversalTime().ToString('o'); elapsed_seconds=($now-$StartedAt).TotalSeconds; result='failed'; statistics=@{} }
        if (Test-Path -LiteralPath $resultPath) {
            $record = Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($record.run_id -eq $RunId -and $record.batch -eq $BatchName) {
                foreach ($key in @('group','started_at','ended_at','elapsed_seconds','result','statistics')) { $data[$key] = $record.$key }
            }
        }
        if ($Failed) { $data.result = 'failed' }
        $data.simulate = $config.Simulate -or $BatchName -eq 'Test'
        try { $safety = Get-BgiCompletionSafety $Session $BatchName -AllowControllerShutdown:$config.AllowControllerShutdown }
        catch { $safety = @{queue_clear=$false;bgi_closed=$false;session_verified=$false;other_users_clear=$false} }
        foreach ($key in $safety.Keys) { $data[$key] = $safety[$key] }
        $decision = Invoke-BgiHomeAssistant $config 'batch_finished' $data
        Write-RunLog "HA 批次结果：$($decision.reason)"
        if ($decision.accepted -ne $true) { Send-BatchNotification "$prefix｜HA：$($decision.reason)"; return }
        $logoffResult = 'skipped'
        $loggedOff = $false
        if ($decision.accepted -eq $true) {
            $safety = Get-BgiCompletionSafety $Session $BatchName -AllowControllerShutdown:$config.AllowControllerShutdown
            $permit = Invoke-BgiHomeAssistant $config 'authorize_logoff' (@{run_id=$RunId} + $safety)
            if ($permit.logoff -eq $true) {
                if ($data.simulate) { $logoffResult = 'completed' }
                else {
                    if (-not $safety.queue_clear -or -not $safety.bgi_closed -or -not $safety.session_verified) { throw '注销前 BGI 会话或队列校验失败' }
                    $connect = Get-ScheduledTask -TaskName 'BetterGI-RDP-Connect' -ErrorAction Stop
                    if ($connect.State -in 'Running','Queued') { Stop-ScheduledTask -TaskName 'BetterGI-RDP-Connect' -ErrorAction Stop; $stoppedConnect = $true }
                    $safety = Get-BgiCompletionSafety $Session $BatchName -AllowControllerShutdown:$config.AllowControllerShutdown
                    if (-not $safety.queue_clear -or -not $safety.bgi_closed -or -not $safety.session_verified) { throw '停止专用连接后会话或队列状态已变化' }
                    & "$env:SystemRoot\System32\logoff.exe" ([string]$Session.Id)
                    if ($LASTEXITCODE -ne 0) { throw 'BGI 会话注销指令失败' }
                    $deadline = (Get-Date).AddSeconds(15)
                    do {
                        Start-Sleep -Seconds 1
                        $safety = Get-BgiCompletionSafety $Session $BatchName -LoggedOff -AllowControllerShutdown:$config.AllowControllerShutdown
                    } while (-not $safety.session_verified -and (Get-Date) -lt $deadline)
                    if (-not $safety.session_verified) { throw '未确认 BGI 会话已经注销' }
                    $loggedOff = $true
                    $logoffResult = 'completed'
                    Write-RunLog "已注销专用 BGI 会话 $($Session.Id)。"
                }
            }
        }
        $safety = Get-BgiCompletionSafety $Session $BatchName -LoggedOff:$loggedOff -AllowControllerShutdown:$config.AllowControllerShutdown
        $final = Invoke-BgiHomeAssistant $config 'complete' (@{run_id=$RunId;logoff_result=$logoffResult} + $safety)
        Write-RunLog "HA 收尾判断：$($final.reason)"
        if (-not $final.shutdown) { Send-BatchNotification "$prefix｜HA：$($final.reason)" }
    }
    catch {
        # HTTP 响应可能包含敏感请求信息；仅输出固定诊断。
        if ($stoppedConnect -and -not $loggedOff) {
            try {
                $remaining = @([BgiRdpSessions]::GetSessions() | Where-Object { $_.Id -eq $Session.Id -and $_.Account -ieq $workerAccount })
                if ($remaining.Count -eq 1) { Start-ScheduledTask -TaskName 'BetterGI-RDP-Connect' -ErrorAction Stop }
            } catch { Write-RunLog '恢复专用连接任务失败。' }
        }
        Write-RunLog 'HA 联动或会话校验失败，停止后续自动电源操作。'
        Send-BatchNotification "$prefix｜HA 联动或会话校验失败，请查看控制器日志。"
    }
    finally {
        if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue }
    }
}

# 仅写入本次批次的进度快照，供管理代理轮询；不影响实际游戏执行。
function Write-BgiProgress([string]$RunId, [string]$Status, [string]$Progress) {
    if ($RunId -notmatch '^[0-9a-f-]{36}$') { return }
    try {
        $path = Join-Path $PSScriptRoot ('progress-' + $RunId + '.json')
        $temp = $path + '.tmp'
        @{status=$Status;progress=$Progress} | ConvertTo-Json -Compress | Set-Content -LiteralPath $temp -Encoding UTF8
        if (Test-Path -LiteralPath $path) { [IO.File]::Replace($temp,$path,[NullString]::Value) } else { [IO.File]::Move($temp,$path) }
    } catch { Write-RunLog '进度快照写入失败。' }
}
