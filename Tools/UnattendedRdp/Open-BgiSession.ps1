#requires -Version 5.1
param([string]$BetterGiRoot = 'C:\Program Files\BetterGI', [string]$ConsoleUser = 'jerry', [string]$WorkerUser = 'BGI')
$ErrorActionPreference='Stop'
try {
    $controller=Join-Path $PSScriptRoot 'Invoke-RdpSchedule.ps1'
    $sessions=@(& $controller -Batch ConnectOnly -Preview -BetterGiRoot $BetterGiRoot -ConsoleUser $ConsoleUser -WorkerUser $WorkerUser | Where-Object {$_.Account -ieq "$env:COMPUTERNAME\$WorkerUser" -and $_.State -eq 0 -and $_.Protocol -eq 2})
    $selected=$null
    $pinFile=Join-Path $PSScriptRoot 'PreferredBgiSession.json'
    if(Test-Path -LiteralPath $pinFile){
        $pin=Get-Content -LiteralPath $pinFile -Raw -Encoding UTF8|ConvertFrom-Json
        $boot=(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks.ToString()
        if($pin.BootId -eq $boot){$selected=$sessions|Where-Object Id -eq $pin.SessionId|Select-Object -First 1}
    }
    if(-not $selected -and $sessions.Count -eq 1){$selected=$sessions[0]}
    if(-not $selected){throw '无法确定当前活动的专用 BGI 会话，请检查连接任务。'}
    Start-Process -FilePath "$env:SystemRoot\System32\mstsc.exe" -ArgumentList "/v:127.0.0.1 /shadow:$($selected.Id) /control /noConsentPrompt"
}
catch{
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.MessageBox]::Show($_.Exception.Message,'BGI 实时监控')|Out-Null
}