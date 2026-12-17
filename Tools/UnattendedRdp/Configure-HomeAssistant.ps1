#requires -Version 5.1
#requires -RunAsAdministrator
param([Parameter(Mandatory)][uri]$Url, [switch]$AllowHttp, [switch]$EnableActions, [switch]$AllowControllerShutdown)
$ErrorActionPreference='Stop'
if ($Url.Scheme -ne 'https' -and -not ($AllowHttp -and $Url.Scheme -eq 'http')) { throw '请使用 HTTPS；可信隔离局域网才显式使用 -AllowHttp。' }
if ($Url.UserInfo -or $Url.Query -or $Url.Fragment) { throw 'HA 地址不可包含凭据、查询或片段。' }
$directory = Join-Path $env:ProgramData 'BetterGI-RdpScheduler'
if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw '请先部署 RDP 调度器。' }
$path = Join-Path $directory 'home-assistant.local.json'
if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '配置路径不能是重解析点。' }
$secure = Read-Host '请输入 HA 管理员专用长期访问令牌' -AsSecureString
$ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try {
    Add-Type -AssemblyName System.Security
    $token = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    if ([string]::IsNullOrWhiteSpace($token)) { throw '令牌不能为空。' }
    $encrypted = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($token), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    # 先写入管理员/SYSTEM 独占的临时文件，再发布配置。
    $temporary = Join-Path $directory ([guid]::NewGuid().ToString() + '.tmp')
    New-Item -ItemType File -Path $temporary | Out-Null
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach ($id in 'S-1-5-18','S-1-5-32-544') {
        $sid = New-Object Security.Principal.SecurityIdentifier($id)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid,'FullControl','Allow')))
    }
    Set-Acl -LiteralPath $temporary -AclObject $acl
    @{url=$Url.AbsoluteUri;token=[Convert]::ToBase64String($encrypted);simulate=(-not $EnableActions);allow_controller_shutdown=[bool]$AllowControllerShutdown} | ConvertTo-Json -Compress | Set-Content -LiteralPath $temporary -Encoding UTF8
    Move-Item -LiteralPath $temporary -Destination $path -Force
    Set-Acl -LiteralPath $path -AclObject $acl
    Write-Output 'HA 配置已保存，默认模拟收尾。'
}
finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr); if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Force } }
