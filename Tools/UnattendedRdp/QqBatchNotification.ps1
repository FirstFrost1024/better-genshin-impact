function Send-BatchNotification([string]$Message, [ref]$Succeeded) {
    if ($Succeeded) { $Succeeded.Value = $false }
    try {
        $configPath = Join-Path $root 'User\config.json'
        $config = ([IO.File]::ReadAllText($configPath, [Text.Encoding]::UTF8) | ConvertFrom-Json).notificationConfig
        if (-not $config.qqNotificationEnabled) {
            Write-RunLog 'QQ 通知已关闭，跳过本条批次提醒。'
            return
        }
        if (-not $config.qqAppId -or -not $config.qqClientSecret) { throw 'QQ 机器人凭据不完整' }
        $targets = @()
        if ($config.qqOpenId) { $targets += 'users/' + [uri]::EscapeDataString($config.qqOpenId) }
        if ($config.qqGroupOpenId) { $targets += 'groups/' + [uri]::EscapeDataString($config.qqGroupOpenId) }
        if ($targets.Count -eq 0) { throw 'QQ 机器人未配置接收目标' }

        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $tokenBody = @{ appId = $config.qqAppId; clientSecret = $config.qqClientSecret } | ConvertTo-Json -Compress
        $token = Invoke-RestMethod -Method Post -Uri 'https://bots.qq.com/app/getAppAccessToken' -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($tokenBody)) -TimeoutSec 15 -MaximumRedirection 0
        if (-not $token.access_token) { throw 'QQ 机器人未返回访问令牌' }
        $headers = @{ Authorization = 'QQBot ' + $token.access_token }
        # 文本发送请求非幂等，避免自动重试造成重复推送。
        $payload = if ($config.qqMessageFormat -eq 'markdown') {
            @{ msg_type = 2; markdown = @{ content = $Message } }
        } else {
            @{ msg_type = 0; content = $Message }
        }
        $body = [Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 4 -Compress))
        $sent = 0
        foreach ($target in $targets) {
            try {
                Invoke-RestMethod -Method Post -Uri ('https://api.sgroup.qq.com/v2/' + $target + '/messages') -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 15 -MaximumRedirection 0 | Out-Null
                $sent++
            }
            catch {
                $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { '网络或请求错误' }
                Write-RunLog "QQ 批次提醒发送失败（$status）。"
            }
        }
        Write-RunLog "QQ 批次提醒已发送 $sent/$($targets.Count) 个目标。"
        if ($Succeeded) { $Succeeded.Value = ($sent -eq $targets.Count) }
    }
    catch {
        # 通知失败不影响任务，日志避免输出令牌、接收 ID 或请求响应正文。
        $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { '配置或网络错误' }
        Write-RunLog "QQ 批次提醒未发送（$status）。"
    }
}