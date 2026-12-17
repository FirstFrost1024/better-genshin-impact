#requires -Version 5.1
# 供 HA 固定 SSH 命令调用，仅验证关机前现场状态。
$ErrorActionPreference = 'Stop'
try {
    . (Join-Path $PSScriptRoot 'BgiSessions.ps1')
    $sessions = @([BgiRdpSessions]::GetSessions())
    $config = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'home-assistant.local.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $allowJerry = $config.allow_controller_shutdown -is [bool] -and $config.allow_controller_shutdown
    $other = @($sessions | Where-Object { $_.Account -ine "$env:COMPUTERNAME\BGI" -and -not ($allowJerry -and $_.Account -ieq "$env:COMPUTERNAME\jerry") })
    $activeWorkers = @($sessions | Where-Object { $_.Account -ieq "$env:COMPUTERNAME\BGI" -and $_.State -ne 4 })
    if ($other.Count -or $activeWorkers.Count -gt 1) { throw 'Other user session' }
    if (@(Get-Process BetterGI -ErrorAction SilentlyContinue).Count) { throw 'BetterGI process running' }
    $active = @(Get-ScheduledTask -TaskName 'BetterGI-*' | Where-Object { $_.State -in 'Running','Queued' -and $_.TaskName -notin 'BetterGI-RDP-Connect','BetterGI-HA-Agent' })
    if ($active.Count -gt 1 -or @($active | Where-Object { $_.TaskName -notin 'BetterGI-每日早进行','BetterGI-每日晚进行' }).Count) { throw 'Pending scheduled task' }
    $controllers = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match '(?i)Invoke-RdpSchedule\.ps1' })
    if ($controllers.Count -gt 1) { throw 'Pending controller' }
    Write-Output 'BGI_SHUTDOWN_READY'
    exit 0
} catch {
    Write-Output 'BGI_SHUTDOWN_BLOCKED'
    exit 1
}
