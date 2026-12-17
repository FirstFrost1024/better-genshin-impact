#requires -Version 5.1
param([string]$BetterGiRoot='C:\Program Files\BetterGI',[string]$ConsoleUser='jerry',[string]$WorkerUser='BGI')
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'HomeAssistantCompletion.ps1')
$statePath = Join-Path $PSScriptRoot 'ha-agent-state.json'
$agentLog = Join-Path $PSScriptRoot 'ha-agent.log'
function Write-AgentLog([string]$Message) {
    Add-Content -LiteralPath $agentLog -Value ('[{0:o}] {1}' -f (Get-Date),$Message) -Encoding UTF8
}
function Save-AgentState($State) {
    $temp = $statePath + '.tmp'
    $State | ConvertTo-Json -Compress | Set-Content -LiteralPath $temp -Encoding UTF8
    if (Test-Path -LiteralPath $statePath) { [IO.File]::Replace($temp,$statePath,[NullString]::Value) } else { [IO.File]::Move($temp,$statePath) }
}
# 持久化领取记录先于启动；进程消失时上报失败，绝不重跑不确定的旧 ID。
$state = if (Test-Path -LiteralPath $statePath) { Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json } else { [pscustomobject]@{run_id='';status='idle';pid=0} }
$process = $null
while ($true) {
    try {
        $config = Get-HomeAssistantConfiguration
        if (-not $config) { throw 'HA configuration missing' }
        $groups = @(Get-ChildItem -LiteralPath (Join-Path $BetterGiRoot 'User\ScriptGroup') -Filter '*.json' -File | Select-Object -ExpandProperty BaseName)
        $progress = ''
        if ($state.status -in 'claimed','waiting_session','waiting_game','running') {
            $live = if ($state.pid -gt 0) { Get-CimInstance Win32_Process -Filter "ProcessId=$($state.pid)" } else { $null }
            if (-not $live -or $live.CommandLine -notmatch [regex]::Escape($state.run_id) -or $live.CommandLine -notmatch 'Invoke-RdpSchedule\.ps1') {
                $exitCode = if ($process -and $process.HasExited) { [string]$process.ExitCode } else { 'unknown' }
                $state.status = if ($exitCode -eq '0') { 'completed' } else { 'failed' }
                Write-AgentLog "批次 $($state.run_id) 控制器已结束，退出码 $exitCode，状态 $($state.status)。"
                Save-AgentState $state
            } else {
                $progressPath = Join-Path $PSScriptRoot ('progress-' + $state.run_id + '.json')
                if (Test-Path -LiteralPath $progressPath) {
                    $current = Get-Content -LiteralPath $progressPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    $state.status = $current.status
                    $progress = $current.progress
                }
            }
        }
        $response = Invoke-BgiHomeAssistant $config 'poll' @{groups=$groups;run_id=$state.run_id;status=$state.status;progress=$progress}
        if ($state.status -in 'completed','failed') {
            $progressPath = Join-Path $PSScriptRoot ('progress-' + $state.run_id + '.json')
            Remove-Item -LiteralPath $progressPath -Force -ErrorAction SilentlyContinue
            $state.status='idle';$state.pid=0
            Save-AgentState $state
            $process=$null
        }
        if ($response.job -and $state.status -eq 'idle') {
            $job = $response.job
            if ($job.run_id -notmatch '^[0-9a-f-]{36}$' -or [guid]::Parse($job.run_id).ToString() -ne $job.run_id -or $job.batch -notin 'Morning','Evening','Group') { throw 'Invalid job' }
            if ($job.run_id -eq $state.run_id) { throw 'Repeated job ID' }
            $state.run_id=$job.run_id; $state.status='claimed';$state.pid=0
            Save-AgentState $state
            if ($config.Simulate -or ($job.batch -eq 'Group' -and $job.group -cnotin $groups)) {
                # 模拟状态绝不启动游戏；后端接口组合由隔离测试执行。
                Write-AgentLog '模拟模式或配置组已失效，跳过任务。'
                $state.status='failed';Save-AgentState $state
            } else {
                $script = Join-Path $PSScriptRoot 'Invoke-RdpSchedule.ps1'
                # PowerShell 5.1 的 -File 参数解析将独立的 "-" 当作参数标记，而非字符串值。
                # 对非 Group 批次也传入安全的 Base64 占位符，避免控制器尚未启动就退出。
                $group = if ($job.batch -eq 'Group') { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$job.group)) } else { 'LQ==' }
                $args = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $script + '" -Batch ' + $job.batch + ' -RunId ' + $job.run_id + ' -GroupEncoded "' + $group + '" -BetterGiRoot "' + $BetterGiRoot + '" -ConsoleUser "' + $ConsoleUser + '" -WorkerUser "' + $WorkerUser + '"'
                $process = Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $args -WindowStyle Hidden -PassThru
                $state.pid=$process.Id;$state.status='waiting_session';Save-AgentState $state
                Write-AgentLog "已领取 $($job.batch) 批次 $($state.run_id)，启动控制器 PID $($state.pid)。"
            }
        }
    }
    catch { Write-AgentLog 'HA 通信或调度失败，本轮不启动新任务。' }
    Start-Sleep -Seconds 5
}
