#requires -Version 5.1
param([Parameter(Mandatory)][ValidateSet('ConnectOnly','Morning','Evening','Test','Group')][string]$Batch,[switch]$Preview,[switch]$ResumeExisting,[string]$RunId,[string]$GroupEncoded='LQ==',[string]$BetterGiRoot = 'C:\Program Files\BetterGI',[string]$ConsoleUser = 'jerry',[string]$WorkerUser = 'BGI')
$ErrorActionPreference='Stop'
$root = [IO.Path]::GetFullPath($BetterGiRoot)
$prefix=switch($Batch){
    'Morning' {'每日早进行'}
    'Evening' {'每日晚进行'}
    'Test' {'便携轴承测试'}
    'Group' {'指定配置组'}
    'ConnectOnly' {'BGI远程桌面连接'}
}
$controllerAccount="$env:COMPUTERNAME\$ConsoleUser"
$workerAccount="$env:COMPUTERNAME\$WorkerUser"
$runLog=Join-Path $PSScriptRoot ('rdp-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f (Get-Date),$Batch,$PID)
function Write-RunLog([string]$Message,[datetime]$At=(Get-Date)){
    $line='[{0:yyyy-MM-dd HH:mm:ss.fff}] [{1}] {2}' -f $At,$prefix,$Message
    Add-Content -LiteralPath $runLog -Value $line -Encoding UTF8
    Write-Host $line
}
. (Join-Path $PSScriptRoot 'QqBatchNotification.ps1')
. (Join-Path $PSScriptRoot 'HomeAssistantCompletion.ps1')

. (Join-Path $PSScriptRoot 'BgiSessions.ps1')

# 保存本轮开机所选专用会话；重启后会话 ID 可能重用，因此同时记录开机标识。
$preferredPath=Join-Path $PSScriptRoot 'PreferredBgiSession.json'
$bootId=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks.ToString()
function Get-PreferredBgiSessionId {
    if(-not(Test-Path -LiteralPath $preferredPath)){return 0}
    try{
        $record=Get-Content -LiteralPath $preferredPath -Raw -Encoding UTF8|ConvertFrom-Json
        if($record.BootId -ne $bootId){return 0}
        $stillExists=@([BgiRdpSessions]::GetSessions()|Where-Object {$_.Id -eq $record.SessionId -and $_.Account -ieq $workerAccount})
        if($stillExists.Count -eq 1){return [int]$record.SessionId}
    }catch{}
    return 0
}
function Save-PreferredBgiSession($Session){
    @{BootId=$bootId;SessionId=$Session.Id;Account=$Session.Account;UpdatedAt=(Get-Date).ToString('o')}|ConvertTo-Json -Compress|Set-Content -LiteralPath $preferredPath -Encoding UTF8
}
function Get-ActiveBgiSession([int]$PreferredSessionId=0) {
    $sessions=@([BgiRdpSessions]::GetSessions() | Where-Object { $_.Account -ieq $workerAccount -and $_.State -eq 0 -and $_.Protocol -eq 2 })
    if($PreferredSessionId -gt 0){
        return ($sessions | Where-Object Id -eq $PreferredSessionId | Select-Object -First 1)
    }
    if($sessions.Count -gt 1){
        # 首次选择若发现多个会话，优先识别已经启动 BetterGI 的唯一活动会话。
        $processSessions=@(Get-Process BetterGI -ErrorAction SilentlyContinue | Where-Object Path -eq (Join-Path $root 'BetterGI.exe') | Select-Object -ExpandProperty SessionId -Unique)
        $matches=@($sessions | Where-Object {$_.Id -in $processSessions})
        if($matches.Count -eq 1){return $matches[0]}
        throw '存在多个未指定的 BGI 活动会话，无法确定挂机目标。'
    }
    if($sessions.Count -eq 1){return $sessions[0]}
}
function Get-JerryConsoleSession {
    $id=[BgiRdpSessions]::WTSGetActiveConsoleSessionId()
    [BgiRdpSessions]::GetSessions() | Where-Object { $_.Id -eq $id -and $_.Account -ieq $controllerAccount -and $_.State -eq 0 }
}
function Connect-BgiSession($folder,[int]$PreferredSessionId=0){
    if($PreferredSessionId -le 0){$PreferredSessionId=Get-PreferredBgiSessionId}
    $bgi=Get-ActiveBgiSession $PreferredSessionId
    if($bgi){return $bgi}
    # 等待 Windows 自动登录 jerry，再从实际控制台通过保存的凭据建立本机 RDP。
    $deadline=(Get-Date).AddMinutes(3)
    do {
        $console=Get-JerryConsoleSession
        if($console){break}
        Start-Sleep -Seconds 5
    } while((Get-Date) -lt $deadline)
    if(-not $console){throw '未找到预设账户的活动控制台会话，请检查开机自动登录或当前控制台账户。'}
    $connect=$folder.GetTask('BetterGI-RDP-Connect')
    if($connect.State -eq 4){
        Write-RunLog '已有专用 RDP 客户端，等待自动重连。'
        for($i=0;$i -lt 4;$i++){
            Start-Sleep -Seconds 5
            $bgi=Get-ActiveBgiSession $PreferredSessionId
            if($bgi){return $bgi}
        }
        # 仅重启本自动化的专用连接任务。
        $connect.Stop(0)
        Start-Sleep -Seconds 2
    }
    Write-RunLog "在控制台会话 $($console.Id) 连接 127.0.0.2（BGI）。"
    $instance=$connect.RunEx($null,4,[int]$console.Id,$controllerAccount)
    if(-not $instance){throw '无法启动专用 RDP 客户端。'}
    $deadline=(Get-Date).AddMinutes(2)
    do {
        Start-Sleep -Seconds 3
        $bgi=Get-ActiveBgiSession $PreferredSessionId
        if($bgi){return $bgi}
    } while((Get-Date) -lt $deadline)
    throw 'BGI 远程桌面未在 2 分钟内进入活动状态，请检查本机 RDP 登录和保存凭据。'
}
if($Preview){
    [BgiRdpSessions]::GetSessions() | Select-Object Id,Account,Station,State,Protocol
    return
}

# 整体调度串行化，保证早晚任务不会争抢挂机会话。
$mutex=New-Object Threading.Mutex($false,'Global\BetterGI-RdpController')
$locked=$false
# 非指定组任务无需组名，但传给工作任务的 PowerShell -File 参数必须为安全的非空 Base64 值。
if ($Batch -ne 'Group') { $GroupEncoded = 'LQ==' }
$managedRun = [bool]$RunId
if (-not $RunId) { $RunId=[guid]::NewGuid().ToString() }
if ($RunId -notmatch '^[0-9a-f-]{36}$' -or [guid]::Parse($RunId).ToString() -ne $RunId) { throw '运行 ID 无效' }
$controllerStarted=Get-Date
$session=$null
$reported=$false
try {
    Write-RunLog 'RDP 调度触发。'
    try { $locked=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked=$true }
    if(-not $locked){
        Write-RunLog '前一批任务仍在运行，等待。'
        try { $locked=$mutex.WaitOne([TimeSpan]::FromHours(12)) } catch [Threading.AbandonedMutexException] { $locked=$true }
    }
    if(-not $locked){throw '等待前一批远程任务超时。'}
    $scheduler=New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    $folder=$scheduler.GetFolder('\')
    if ($Batch -ne 'ConnectOnly') { Write-BgiProgress $RunId waiting_session '等待建立 BGI 远程会话' }
    $session=Connect-BgiSession $folder
    Save-PreferredBgiSession $session
    Write-RunLog "BGI 远程会话已就绪：Account=$($session.Account)，SessionId=$($session.Id)。"
    if($Batch -eq 'ConnectOnly'){return}
    # 通过 BGI 账户的交互令牌与实际会话 ID 下发工作任务。
    $workerName='BetterGI-RDP-Worker-'+$Batch
    $worker=$folder.GetTask($workerName)
    if($ResumeExisting){
        # 只恢复监控仍在运行的工作任务；如果原任务已结束，则直接返回，不重复启动游戏。
        if($worker.State -notin 2,4){
            Write-RunLog "原工作任务 $workerName 已结束，无需恢复监控。"
            return
        }
        $dispatchedAt=(Get-ScheduledTaskInfo -TaskName $workerName).LastRunTime
        Write-RunLog "恢复监控 $Batch 的既有工作任务，专用会话 $($session.Id)。"
    }else{
        if($worker.State -in 2,4){throw "工作任务 $workerName 已经在执行。"}
        $dispatchedAt=Get-Date
        $instance=$worker.RunEx([string[]]@([string]$session.Id,$RunId,[string]$GroupEncoded),4,[int]$session.Id,$workerAccount)
        if(-not $instance){throw '调度器未返回 BGI 工作任务实例。'}
        Write-RunLog "已将 $Batch 调度下发至 BGI 远程会话 $($session.Id)。"
    }
    $deadline=$dispatchedAt.AddHours(13)
    do {
        Start-Sleep -Seconds 5
        $state=(Get-ScheduledTask -TaskName $workerName).State
        $info=Get-ScheduledTaskInfo -TaskName $workerName
        if($state -notin 'Running','Queued' -and $info.LastRunTime -ge $dispatchedAt.AddSeconds(-2)){break}
        if((Get-Date) -gt $dispatchedAt.AddSeconds(45) -and $info.LastRunTime -lt $dispatchedAt.AddSeconds(-2)){throw '工作任务未记录启动，请检查计划任务。'}
        if($state -in 'Running','Queued'){
            $active=Get-ActiveBgiSession ([int]$session.Id)
            if(-not $active){
                Write-RunLog 'BGI 远程连接中断，尝试恢复。'
                $active=Connect-BgiSession $folder ([int]$session.Id)
            }
            if($active.Id -ne $session.Id){throw 'BGI 已连接到不同会话，无法保证原任务桌面的可用性。'}
        }
    } while((Get-Date) -lt $deadline)
    if($state -in 'Running','Queued'){throw '等待 BGI 工作任务超时。'}
    $code=[uint32]$info.LastTaskResult
    Write-RunLog ("BGI 工作任务结束，退出码 0x{0:X8}。" -f $code)
    if($code -ne 0){throw ("BGI 工作任务未正常结束，退出码 0x{0:X8}。" -f $code)}
    if (-not $ResumeExisting) {
        $reported=$true
        Complete-HomeAssistantBatch -RunId $runId -BatchName $Batch -StartedAt $controllerStarted -Session $session
    }
}
catch {
    $reason=$_.Exception.Message
    Write-RunLog "远程调度失败：$reason"
    Send-BatchNotification "$prefix｜远程调度异常。原因：$reason"
    if ($Batch -ne 'ConnectOnly' -and -not $reported -and -not $ResumeExisting) {
        Complete-HomeAssistantBatch -RunId $runId -BatchName $Batch -StartedAt $controllerStarted -Session $session -Failed
    }
    exit 1
}
finally {
    if (-not $managedRun) { Remove-Item -LiteralPath (Join-Path $PSScriptRoot ('progress-' + $RunId + '.json')) -Force -ErrorAction SilentlyContinue }
    if($locked){$mutex.ReleaseMutex()}
    $mutex.Dispose()
}
