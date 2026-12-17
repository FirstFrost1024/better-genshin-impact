#requires -Version 5.1
#requires -RunAsAdministrator
param(
    [string]$BetterGiRoot = 'C:\Program Files\BetterGI',
    [string]$ConsoleUser = 'jerry',
    [string]$WorkerUser = 'BGI',
    [datetime]$TestAt = [datetime]::MinValue,
    [switch]$EnableBgiShadowControl,
    [switch]$StartSessionNow,
    [switch]$UseHomeAssistantScheduler,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'
$BetterGiRoot = [IO.Path]::GetFullPath($BetterGiRoot)
$installDir = Join-Path $env:ProgramData 'BetterGI-RdpScheduler'
$logDir = Join-Path $BetterGiRoot 'User\ScheduledGroups'
$scriptNames = @(
    'Invoke-RdpSchedule.ps1', 'Open-BgiSession.ps1', 'QqBatchNotification.ps1',
    'Run-ScheduledGroups.ps1', 'Get-PickStatistics.ps1', 'HomeAssistantCompletion.ps1', 'Configure-HomeAssistant.ps1', 'Invoke-HomeAssistantAgent.ps1', 'BgiSessions.ps1', 'Test-BgiShutdownReady.ps1', 'Restore-AutologonAccount.cmd',
    '复现提示词.md', 'README.md'
)
$console = Get-LocalUser -Name $ConsoleUser
$worker = Get-LocalUser -Name $WorkerUser
if (-not $console.Enabled -or -not $worker.Enabled -or $console.SID -eq $worker.SID) {
    throw '需要两个不同且已启用的本地用户，分别用于控制台与 BGI 挂机。'
}
$consoleAccount = "$env:COMPUTERNAME\$ConsoleUser"
$workerAccount = "$env:COMPUTERNAME\$WorkerUser"
$admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' | ForEach-Object { $_.SID.Value })
if ($worker.SID.Value -notin $admins) { throw '专用 BGI 用户需要管理员权限。' }
if (-not (Test-Path -LiteralPath (Join-Path $BetterGiRoot 'BetterGI.exe') -PathType Leaf) -or
    -not (Test-Path -LiteralPath (Join-Path $BetterGiRoot 'User\ScriptGroup') -PathType Container)) {
    throw '找不到 BetterGI Release 或调度器配置目录，请检查 BetterGiRoot。'
}
if ($TestAt -ne [datetime]::MinValue -and $TestAt -le (Get-Date)) { throw 'TestAt 必须是未来的本地时间。' }

# 凭据只从当前登录用户的 Windows 凭据管理器判断是否存在，不打印用户名或密码。
$currentAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$credentialExists = $false
if ($currentAccount -ieq $consoleAccount) {
    $credentialExists = [bool]((cmdkey.exe /list:TERMSRV/127.0.0.2 | Out-String) -match 'TERMSRV/127\.0\.0\.2')
}
$winlogon = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' |
    Select-Object AutoAdminLogon, DefaultUserName
$autologonReady = $winlogon.AutoAdminLogon -eq '1' -and $winlogon.DefaultUserName -ieq $ConsoleUser
$workerHive = "Registry::HKEY_USERS\$($worker.SID.Value)"
[pscustomobject]@{
    BetterGiRoot = $BetterGiRoot
    ControllerAccount = $consoleAccount
    WorkerAccount = $workerAccount
    RemoteAddress = '127.0.0.2'
    Resolution = '1920x1080'
    DailyMorning = '04:10'
    DailyEvening = '22:00'
    AutoLogonReady = $autologonReady
    SavedRdpCredentialFound = $credentialExists
    WorkerProfileLoaded = (Test-Path -LiteralPath $workerHive)
    TestAt = if ($TestAt -ne [datetime]::MinValue) { $TestAt } else { '保留现有测试计划或仅创建手动入口' }
    DeploymentDirectory = $installDir
    Apply = [bool]$Apply
} | Format-List

# 默认为只读检查，避免升级时无意重建正在运行的任务。
if (-not $Apply) {
    Write-Output '预览完成。需要部署时，在管理员 PowerShell 中增加 -Apply 参数。'
    return
}
if ($currentAccount -ine $consoleAccount -or -not $credentialExists) {
    throw '请使用控制台账户登录并在 Windows 凭据管理器中保存 127.0.0.2 对应的 BGI RDP 凭据。'
}
if (-not $autologonReady) { throw '请先使用 Autologon 配置控制台用户自动登录。' }
if ($EnableBgiShadowControl -and -not (Test-Path -LiteralPath $workerHive)) {
    throw '请先登录 BGI 账户，使该用户注册表已加载，再启用仅 BGI 用户的影子控制设置。'
}
if ($UseHomeAssistantScheduler -and -not (Test-Path -LiteralPath (Join-Path $installDir 'home-assistant.local.json'))) { throw '请先配置 HA 连接。' }
$active = @(Get-ScheduledTask -TaskName 'BetterGI-*' -ErrorAction SilentlyContinue |
    Where-Object { $_.State -in 'Running','Queued' -and $_.TaskName -ne 'BetterGI-RDP-Connect' })
if ($active.Count) { throw ('请等待现有 BGI 定时任务完成：' + (($active | ForEach-Object TaskName) -join '、')) }

# SYSTEM 与管理员是唯一可写入工具脚本的主体，普通用户仅具有读与执行权限。
function Protect-Directory([string]$Path) {
    [IO.Directory]::CreateDirectory($Path) | Out-Null
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "拒绝将高权限脚本部署到重解析点：$Path" }
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $propagate = [Security.AccessControl.PropagationFlags]::None
    foreach ($entry in @(@{Id='S-1-5-18';Rights='FullControl'}, @{Id='S-1-5-32-544';Rights='FullControl'}, @{Id='S-1-5-32-545';Rights='ReadAndExecute'})) {
        $sid = New-Object Security.Principal.SecurityIdentifier($entry.Id)
        $rights = $entry.Rights -as [Security.AccessControl.FileSystemRights]
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, $rights, $inherit, $propagate, [Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# 对已有脚本显式设置文件权限，确保不会保留旧的可写权限。
function Protect-Script([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "脚本路径是重解析点：$Path" }
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($entry in @(@{Id='S-1-5-18';Rights='FullControl'}, @{Id='S-1-5-32-544';Rights='FullControl'}, @{Id='S-1-5-32-545';Rights='ReadAndExecute'})) {
        $sid = New-Object Security.Principal.SecurityIdentifier($entry.Id)
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, ($entry.Rights -as [Security.AccessControl.FileSystemRights]), [Security.AccessControl.AccessControlType]::Allow)
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

Protect-Directory $installDir
[IO.Directory]::CreateDirectory($logDir) | Out-Null
foreach ($name in $scriptNames) {
    $source = Join-Path $PSScriptRoot $name
    $destination = Join-Path $installDir $name
    if ((Test-Path -LiteralPath $destination) -and ((Get-Item -LiteralPath $destination -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "目标文件是重解析点：$destination"
    }
    if ([IO.Path]::GetFullPath($source) -ine [IO.Path]::GetFullPath($destination)) {
        Copy-Item -LiteralPath $source -Destination $destination -Force
    }
    Protect-Script $destination
}
$backupDir = Join-Path $installDir 'OriginalTasks'
Protect-Directory $backupDir

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$mstsc = Join-Path $env:SystemRoot 'System32\mstsc.exe'
$entryScript = Join-Path $installDir 'Invoke-RdpSchedule.ps1'
$workerScript = Join-Path $installDir 'Run-ScheduledGroups.ps1'
$openScript = Join-Path $installDir 'Open-BgiSession.ps1'
$baseArgs = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File '
$accountArgs = ' -BetterGiRoot "' + $BetterGiRoot + '" -ConsoleUser "' + $ConsoleUser + '" -WorkerUser "' + $WorkerUser + '"'
$consolePrincipal = New-ScheduledTaskPrincipal -UserId $consoleAccount -LogonType Interactive -RunLevel Highest
$workerPrincipal = New-ScheduledTaskPrincipal -UserId $workerAccount -LogonType Interactive -RunLevel Highest
$systemPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$normalSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$dailySettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -WakeToRun
$testSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -WakeToRun -StartWhenAvailable

# 修复同名任务而不是另建重复触发器。保留第一次导出的原任务 XML 供回退。
function Install-Task {
    param([string]$Name, $Action, $Principal, $Settings, $Trigger, [string]$Description)
    $existing = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    $parameters = @{ TaskName=$Name; Action=$Action; Principal=$Principal; Settings=$Settings }
    if ($null -ne $Trigger) { $parameters.Trigger = $Trigger }
    if ($existing) {
        $backup = Join-Path $backupDir ($Name + '.xml')
        if (-not (Test-Path -LiteralPath $backup)) { [IO.File]::WriteAllText($backup,(Export-ScheduledTask -TaskName $Name),[Text.Encoding]::Unicode) }
        if ($existing.State -eq 'Running' -and $Name -eq 'BetterGI-RDP-Connect') {
            if ($existing.Actions.Execute -ine $Action.Execute -or $existing.Actions.Arguments -ne $Action.Arguments -or $existing.Principal.UserId -notin $ConsoleUser,$consoleAccount) {
                throw '现有专用 RDP 连接正在运行且配置不同，请在空闲时再部署。'
            }
            Write-Output "保留正在运行的 $Name"
            return
        }
        if ($existing.State -in 'Running','Queued') { throw "任务执行中：$Name" }
        # 工作任务必须只由控制器调用，若已有未知触发器，交由管理员核对。
        if ($Name -like 'BetterGI-RDP-Worker-*' -and @($existing.Triggers | Where-Object { $_ }).Count -ne 0) { throw "工作任务存在非预期触发器：$Name" }
        Set-ScheduledTask @parameters | Out-Null
    } else {
        $parameters.Description = $Description
        Register-ScheduledTask @parameters | Out-Null
    }
    Write-Output "已配置 $Name"
}

$connectAction = New-ScheduledTaskAction -Execute $mstsc -Argument '/v:127.0.0.2 /w:1920 /h:1080'
Install-Task 'BetterGI-RDP-Connect' $connectAction $consolePrincipal $normalSettings $null '从控制台通过保存的 Windows 凭据连接 BGI 用户。'

foreach ($batch in 'Morning','Evening','Test','Group') {
    $args = $baseArgs + '"' + $workerScript + '" -Batch ' + $batch + ' -RequireBgiSession -ExpectedSessionId $(Arg0) -RunId "$(Arg1)" -GroupEncoded "$(Arg2)" -BetterGiRoot "' + $BetterGiRoot + '" -WorkerUser "' + $WorkerUser + '"'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $args -WorkingDirectory $BetterGiRoot
    Install-Task "BetterGI-RDP-Worker-$batch" $action $workerPrincipal $normalSettings $null '在指定 BGI 交互会话执行配置组。'
}
$boot = New-ScheduledTaskTrigger -AtStartup
$boot.Delay = 'PT20S'
$action = New-ScheduledTaskAction -Execute $psExe -Argument ($baseArgs + '"' + $entryScript + '" -Batch ConnectOnly' + $accountArgs) -WorkingDirectory $installDir
Install-Task 'BetterGI-RDP-SessionInit' $action $systemPrincipal $normalSettings $boot '开机后自动建立专用 RDP 会话。'

foreach ($plan in @(@{Name='BetterGI-每日早进行';Batch='Morning';Time='04:10'},@{Name='BetterGI-每日晚进行';Batch='Evening';Time='22:00'})) {
    $at = (Get-Date).Date.Add([TimeSpan]::Parse($plan.Time))
    if ($at -le (Get-Date)) { $at = $at.AddDays(1) }
    $trigger = New-ScheduledTaskTrigger -Daily -At $at
    $action = New-ScheduledTaskAction -Execute $psExe -Argument ($baseArgs + '"' + $entryScript + '" -Batch ' + $plan.Batch + $accountArgs) -WorkingDirectory $installDir
    Install-Task $plan.Name $action $systemPrincipal $dailySettings $trigger '按配置组名称前缀执行每日调度。'
}
$trigger = if ($TestAt -ne [datetime]::MinValue) { New-ScheduledTaskTrigger -Once -At $TestAt } else { $null }
$action = New-ScheduledTaskAction -Execute $psExe -Argument ($baseArgs + '"' + $entryScript + '" -Batch Test' + $accountArgs) -WorkingDirectory $installDir
Install-Task 'BetterGI-一次测试-便携轴承' $action $systemPrincipal $testSettings $trigger '一次性运行便携轴承配置组。'
if ($UseHomeAssistantScheduler) {
    $agentScript = Join-Path $installDir 'Invoke-HomeAssistantAgent.ps1'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument ($baseArgs + '"' + $agentScript + '"' + $accountArgs) -WorkingDirectory $installDir
    $agentSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Install-Task 'BetterGI-HA-Agent' $action $systemPrincipal $agentSettings $boot '轮询 HA 的受限任务队列。'
    foreach ($name in 'BetterGI-每日早进行','BetterGI-每日晚进行','BetterGI-一次测试-便携轴承') { Disable-ScheduledTask -TaskName $name | Out-Null }
    Start-ScheduledTask -TaskName 'BetterGI-HA-Agent'
} else {
    if (Get-ScheduledTask -TaskName 'BetterGI-HA-Agent' -ErrorAction SilentlyContinue) {
        Disable-ScheduledTask -TaskName 'BetterGI-HA-Agent' | Out-Null
    }
}

if ($EnableBgiShadowControl) {
    # 仅修改挂机用户的已加载注册表配置，避免影响其他用户的影子会话规则。
    $policy = Join-Path $workerHive 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
    if (-not (Test-Path -LiteralPath $policy)) { New-Item -Path $policy -Force | Out-Null }
    New-ItemProperty -LiteralPath $policy -Name Shadow -PropertyType DWord -Value 2 -Force | Out-Null
}

$shell = New-Object -ComObject WScript.Shell
$link = $shell.CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'BGI 挂机监控.lnk'))
$link.TargetPath = $psExe
$link.Arguments = '-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $openScript + '"' + $accountArgs
$link.WorkingDirectory = $installDir
$link.IconLocation = $mstsc + ',0'
$link.Description = '实时查看并控制当前专用 BGI 挂机会话'
$link.Save()

if ($StartSessionNow) { Start-ScheduledTask -TaskName 'BetterGI-RDP-SessionInit' }
Get-ScheduledTask -TaskName 'BetterGI-每日早进行','BetterGI-每日晚进行','BetterGI-RDP-SessionInit','BetterGI-一次测试-便携轴承' |
    ForEach-Object {
        $info = Get-ScheduledTaskInfo -InputObject $_
        [pscustomobject]@{ Task=$_.TaskName; State=$_.State; NextRun=$info.NextRunTime; User=$_.Principal.UserId }
    } | Format-Table -AutoSize
