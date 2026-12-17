#requires -Version 5.1
param(
    [Parameter(Mandatory)]
    [ValidateSet('Morning', 'Evening', 'Test', 'Group')]
    [string]$Batch,
    [switch]$Preview,
    [switch]$RequireBgiSession,
    [int]$ExpectedSessionId,
    [string]$RunId,
    [string]$GroupEncoded,
    [string]$BetterGiRoot = 'C:\Program Files\BetterGI',
    [string]$WorkerUser = 'BGI'
)

$ErrorActionPreference = 'Stop'
$root = [IO.Path]::GetFullPath($BetterGiRoot)
$exe = Join-Path $root 'BetterGI.exe'
$groupDirectory = Join-Path $root 'User\ScriptGroup'
$prefix = switch ($Batch) { 'Morning' { '每日早进行' }; 'Evening' { '每日晚进行' }; 'Test' { '便携轴承测试' }; 'Group' { '指定配置组' } }
$triggerAt = Get-Date
$runLogDirectory = Join-Path $root 'User\ScheduledGroups'
$runLog = Join-Path $runLogDirectory ('scheduled-{0:yyyyMMdd-HHmmss}-{1}-{2}.log' -f $triggerAt, $Batch, $PID)
$utf8 = New-Object System.Text.UTF8Encoding($false)
$sessionId = (Get-Process -Id $PID).SessionId

# 每次触发重新读取文件，编号优先按数字升序，未编号组沿用调度器列表顺序。
function Get-SelectedGroups {
    $groups = foreach ($file in (Get-ChildItem -LiteralPath $groupDirectory -Filter '*.json' -File)) {
        if ($Batch -eq 'Group') {
            $selected = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($GroupEncoded))
            if ($file.BaseName -cne $selected) { continue }
        } elseif ($Batch -eq 'Test') {
            if ($file.BaseName -cne '便携轴承') { continue }
        } elseif (-not $file.BaseName.StartsWith($prefix, [StringComparison]::Ordinal)) {
            continue
        }
        $raw = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)
        $group = $raw | ConvertFrom-Json
        if ([string]::IsNullOrWhiteSpace($group.name) -or $null -eq $group.projects) {
            throw "配置组无效：$($file.FullName)"
        }
        $numberMatch = [regex]::Match($file.BaseName, '^' + [regex]::Escape($prefix) + '\s*[#＃]\s*([0-9]+)')
        $number = 0L
        $numbered = $numberMatch.Success -and [long]::TryParse($numberMatch.Groups[1].Value, [ref]$number)
        if ($numberMatch.Success -and -not $numbered) { throw "配置组编号超出范围：$($file.Name)" }
        [pscustomobject]@{
            File = $file; Raw = $raw; Name = [string]$group.name; Index = [int]$group.index
            Count = @($group.projects).Count; Numbered = $numbered; Number = $number
        }
    }
    @($groups | Sort-Object @{ Expression = { -not $_.Numbered } }, Number, Index, @{ Expression = { $_.File.BaseName } })
}

# 记录实际事件时间（包括跨日），每次运行有独立日志。
function Write-RunLog([string]$Message, [datetime]$At = (Get-Date)) {
    $line = '[{0:yyyy-MM-dd HH:mm:ss.fff}] [{1}] {2}' -f $At, $prefix, $Message
    Add-Content -LiteralPath $runLog -Value $line -Encoding UTF8
    Write-Host $line
}

function Format-Duration([TimeSpan]$Elapsed) {
    '{0:00}:{1:00}:{2:00}' -f [Math]::Floor($Elapsed.TotalHours), $Elapsed.Minutes, $Elapsed.Seconds
}

# 沿用 BGI 0.68.0 的 QQ 官方通知接口与当前配置，凭据仅在内存中使用。
# 批次消息由这里发送，配置组消息仍由 BGI 原有通知器发送。
. (Join-Path $PSScriptRoot 'QqBatchNotification.ps1')
. (Join-Path $PSScriptRoot 'Get-PickStatistics.ps1')
. (Join-Path $PSScriptRoot 'HomeAssistantCompletion.ps1')

# BGI 日志按日期滚动，结合日志文件名解析精确事件时间。
function Get-LogEventTime($Match, [string]$FileName) {
    $date = [regex]::Match($FileName, '([0-9]{8})\.log$')
    if (-not $date.Success) { throw "无法识别 BGI 日志日期：$FileName" }
    [datetime]::ParseExact(($date.Groups[1].Value + ' ' + $Match.Groups['stamp'].Value), 'yyyyMMdd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture)
}

# 文件名被直接修改时，BGI 内部 name 也需要同步，避免保存时重新生成旧名文件。
function Sync-GroupName($Group) {
    $newName = $Group.File.BaseName
    if ($Group.Name -ceq $newName) { return }

    if ($Group.Name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) {
        throw "配置组内部名称无效：$($Group.Name)"
    }
    $oldFile = Join-Path $groupDirectory ($Group.Name + '.json')
    $hasDuplicate = $oldFile -ine $Group.File.FullName -and (Test-Path -LiteralPath $oldFile -PathType Leaf)
    if ($hasDuplicate) {
        # BGI 保存尚未同步内部名称的配置组时可能重建旧文件。列表索引可不同，其他内容必须完全一致。
        $current = $Group.Raw | ConvertFrom-Json
        $previous = [IO.File]::ReadAllText($oldFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $current.index = 0
        $previous.index = 0
        if (($current | ConvertTo-Json -Depth 100 -Compress) -cne ($previous | ConvertTo-Json -Depth 100 -Compress)) {
            throw "旧名称文件包含不同配置，请核对重复配置组：$oldFile"
        }
    }

    # 仅修改顶层名称字段，保留其他 JSON 数据与格式。
    $nameMatch = [regex]::Match($Group.Raw, '(?m)^  "name"\s*:\s*"(?:[^"\\]|\\.)*"\s*,')
    if (-not $nameMatch.Success) { throw "无法定位配置组名称：$($Group.File.Name)" }
    $newJsonName = ConvertTo-Json -InputObject $newName -Compress
    $replacement = '  "name": ' + $newJsonName + ','
    $updated = $Group.Raw.Substring(0, $nameMatch.Index) + $replacement + $Group.Raw.Substring($nameMatch.Index + $nameMatch.Length)
    if (($updated | ConvertFrom-Json).name -cne $newName) { throw '配置组名称校验失败' }
    $backupDirectory = Join-Path $runLogDirectory 'RenameBackups'
    [IO.Directory]::CreateDirectory($backupDirectory) | Out-Null
    $suffix = [guid]::NewGuid().ToString('N')
    $temp = Join-Path $groupDirectory ('.rename-' + $suffix + '.tmp')
    $backup = Join-Path $backupDirectory ($Group.File.Name + '.' + $suffix + '.bak')
    try {
        [IO.File]::WriteAllText($temp, $updated, $utf8)
        if ($hasDuplicate) {
            $duplicateBackup = Join-Path $backupDirectory ([IO.Path]::GetFileName($oldFile) + '.' + $suffix + '.duplicate.bak')
            [IO.File]::Move($oldFile, $duplicateBackup)
            Write-RunLog "已备份内容重复的旧名称配置组：$duplicateBackup"
        }
        [IO.File]::Replace($temp, $Group.File.FullName, $backup)
        $Group.Name = $newName
        Write-RunLog "已同步配置组内部名称：$newName"
    }
    finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

# 通过正常窗口关闭流程退出，等待配置保存完成。
function Close-Bgi($Process) {
    $Process.Refresh()
    if ($Process.HasExited) { return }
    Write-RunLog "请求正常退出 BGI（PID $($Process.Id)）"
    if (-not $Process.CloseMainWindow()) {
        throw "无法正常关闭 BGI（PID $($Process.Id)），请检查窗口是否可用。"
    }
    if (-not $Process.WaitForExit(90000)) {
        throw "BGI 未在 90 秒内退出（PID $($Process.Id)），请检查是否有确认窗口或其他实例。"
    }
}

# 仅控制器提供的 UUID 可以关联本次工作任务结果；不读取旧批次文件。
function Save-BgiBatchResult([string]$Outcome, [datetime]$StartAt, [datetime]$EndAt, $Statistics) {
    if ($RunId -notmatch '^[0-9a-f-]{36}$' -or [guid]::Parse($RunId).ToString() -ne $RunId) { return }
    $resultPath = Join-Path $PSScriptRoot ('result-' + $RunId + '.json')
    @{
        run_id = $RunId; batch = $Batch; group = if ($Batch -eq 'Group' -and $names.Count) { $names[0] } else { '' }
        started_at = $StartAt.ToUniversalTime().ToString('o'); ended_at = $EndAt.ToUniversalTime().ToString('o')
        elapsed_seconds = ($EndAt - $StartAt).TotalSeconds; result = $Outcome
        statistics = if ($Statistics) { $Statistics } else { @{} }
    } | ConvertTo-Json -Depth 8 -Compress | Set-Content -LiteralPath $resultPath -Encoding UTF8
}

if ($Preview) {
    $groups = @(Get-SelectedGroups)
    $position = 0
    $groups | ForEach-Object {
        $position++
        [pscustomobject]@{ Order = $position; File = $_.File.Name; InternalName = $_.Name; Number = if ($_.Numbered) { $_.Number } else { '-' }; Index = $_.Index; Tasks = $_.Count }
    }
    return
}

[IO.Directory]::CreateDirectory($runLogDirectory) | Out-Null

# 早晚两个计划共用互斥锁，前一个批次仍在执行时等待它完成。
$mutex = New-Object System.Threading.Mutex($false, 'Global\BetterGI-ScheduledGroups')
$locked = $false
$batchStartAt = $null
$taskStartAt = $null
$taskEndAt = $null
$names = @()
$started = @{}
$finished = @{}
$scriptErrors = @{}
$roundProcessId = 0
$waitingMainUiAt = $null
$waitingReminderSent = $false
try {
    Write-RunLog '定时任务已触发。'
    $actualAccount = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    Write-RunLog "实际运行账户：$actualAccount，Windows 会话：$sessionId。"
    if ($RequireBgiSession -and ($actualAccount -ine "$env:COMPUTERNAME\$WorkerUser" -or $ExpectedSessionId -le 0 -or $sessionId -ne $ExpectedSessionId)) {
        throw "BGI 专用会话校验失败，预期会话 $ExpectedSessionId，实际 $actualAccount / $sessionId。"
    } $triggerAt
    try { $locked = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) {
        Write-RunLog '另一批定时任务尚未结束，等待执行。'
        try { $locked = $mutex.WaitOne([TimeSpan]::FromHours(12)) }
        catch [System.Threading.AbandonedMutexException] { $locked = $true }
    }
    if (-not $locked) { throw '等待另一批任务超时' }

    $groups = @(Get-SelectedGroups)
    if ($groups.Count -eq 0) {
        Write-RunLog "没有匹配 $prefix 的配置组，本次结束。"
        Send-BatchNotification "$prefix｜本次无匹配任务，已结束。时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        Save-BgiBatchResult skipped $triggerAt (Get-Date) $null
        return
    }
    $batchStartAt = Get-Date
    Write-RunLog "批次开始准备，已选中 $($groups.Count) 个配置组。" $batchStartAt
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "找不到 $exe" }

    # 0.68.0 的 --startGroups 仅在从关闭状态启动时执行任务。
    $running = @(Get-Process -Name BetterGI -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
    if (@($running | Where-Object SessionId -ne $sessionId).Count -gt 0) {
        throw 'BGI 存在其他 Windows 会话中的实例，请先正常退出相关实例。'
    }
    foreach ($process in $running) { Close-Bgi $process }

    # 关闭后重新读取，避免覆盖软件退出时保存的配置。
    $groups = @(Get-SelectedGroups)
    if ($groups.Count -eq 0) { throw '关闭 BGI 后未找到匹配的配置组' }
    foreach ($group in $groups) { Sync-GroupName $group }
    $names = @($groups | ForEach-Object { $_.Name })
    $arguments = '--startGroups ' + (($names | ForEach-Object { '"' + $_ + '"' }) -join ' ')
    Write-RunLog ('本次执行顺序：' + ($names -join ' → '))

    # 记录现有日志末尾位置，只监控本次启动的新日志。
    $logDirectory = Join-Path $root 'log'
    $offsets = @{}
    foreach ($file in (Get-ChildItem -LiteralPath $logDirectory -Filter 'better-genshin-impact*.log' -File -ErrorAction SilentlyContinue)) {
        $offsets[$file.FullName] = $file.Length
    }

    $process = Start-Process -FilePath $exe -WorkingDirectory $root -ArgumentList $arguments -PassThru
    $roundProcessId = $process.Id
    $launchAt = Get-Date
    Write-RunLog "BGI 已启动（PID $($process.Id)）" $launchAt
    Write-BgiProgress $RunId waiting_game '等待游戏任务启动'
    $orderText = $names -join ' → '
    Send-BatchNotification ("$prefix｜定时调度启动" + [Environment]::NewLine + "触发：$($triggerAt.ToString('yyyy-MM-dd HH:mm:ss'))" + [Environment]::NewLine + "启动：$($launchAt.ToString('yyyy-MM-dd HH:mm:ss'))" + [Environment]::NewLine + "顺序：$orderText")
    $deadline = $launchAt.AddHours(12)
    $pidPattern = ':P' + $process.Id + ':T\d+\]'
    $header = '(?m)^\[(?<stamp>\d{2}:\d{2}:\d{2}\.\d{3})\] '
    $runnerHeader = $header + '\[INF\] \[[^\r\n]*' + $pidPattern + ' BetterGenshinImpact\.GameTask\.TaskRunner\r?\n'
    $groupHeader = $header + '\[INF\] \[[^\r\n]*' + $pidPattern + ' BetterGenshinImpact\.Service\.ScriptService\r?\n'
    $waitingHeader = $header + '\[INF\] \[[^\r\n]*' + $pidPattern + ' BetterGenshinImpact\.GameTask\.Common\.TaskControl\r?\n'
    $errorPattern = $header + '\[ERR\] \[[^\r\n]*' + $pidPattern + ' BetterGenshinImpact\.(?:Service\.ScriptService|GameTask\.TaskRunner)\r?\n[^\r\n]+'
    $tail = @{}
    $lastProgressAt = [datetime]::MinValue

    # 0.68.0 在整个连续调度完成后记录 TaskRunner 的任务结束日志。
    while ((Get-Date) -lt $deadline -and -not $taskEndAt) {
        foreach ($file in (Get-ChildItem -LiteralPath $logDirectory -Filter 'better-genshin-impact*.log' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $path = $file.FullName
            $offset = if ($offsets.ContainsKey($path)) { [long]$offsets[$path] } else { 0L }
            if ($file.Length -lt $offset) { $offset = 0L; $tail.Remove($path) }
            if ($file.Length -eq $offset) { continue }

            $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $stream.Seek($offset, [IO.SeekOrigin]::Begin) | Out-Null
                $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
                try { $content = [string]$tail[$path] + $reader.ReadToEnd(); $offsets[$path] = $stream.Position }
                finally { $reader.Dispose() }
            }
            finally { $stream.Dispose() }

            if (-not $waitingMainUiAt) {
                $waitingMatch = [regex]::Match($content, ($waitingHeader + '当前不在游戏主界面，等待进入主界面后执行任务'))
                if ($waitingMatch.Success) {
                    $waitingMainUiAt = Get-LogEventTime $waitingMatch $file.Name
                    Write-RunLog '等待进入原神游戏主界面。' $waitingMainUiAt
                    Write-BgiProgress $RunId waiting_game '等待进入游戏主界面'
                }
            }
            if (-not $taskStartAt) {
                $eventMatch = [regex]::Match($content, ($runnerHeader + '→ "任务启动！"'))
                if ($eventMatch.Success) {
                    $taskStartAt = Get-LogEventTime $eventMatch $file.Name
                    Write-RunLog 'BGI 调度任务正式启动。' $taskStartAt
                    Write-BgiProgress $RunId running '调度任务已启动'
                }
            }
            foreach ($name in $names) {
                $namePattern = $groupHeader + '配置组 "' + [regex]::Escape($name) + '" '
                if (-not $started.ContainsKey($name)) {
                    $eventMatch = [regex]::Match($content, ($namePattern + '加载完成，共[0-9]+个脚本，开始执行'))
                    if ($eventMatch.Success) {
                        $started[$name] = Get-LogEventTime $eventMatch $file.Name
                        Write-RunLog "配置组开始：$name" $started[$name]
                        $lastProgressAt = $started[$name]
                        Write-BgiProgress $RunId running "配置组 $($started.Count)/$($names.Count)：$name"
                    }
                }
                if (-not $finished.ContainsKey($name)) {
                    $eventMatch = [regex]::Match($content, ($namePattern + '执行结束'))
                    if ($eventMatch.Success) {
                        $finished[$name] = Get-LogEventTime $eventMatch $file.Name
                        $elapsed = if ($started.ContainsKey($name)) { Format-Duration ($finished[$name] - $started[$name]) } else { '未知' }
                        Write-RunLog "配置组结束：$name（耗时 $elapsed）" $finished[$name]
                        $lastProgressAt = $finished[$name]
                        Write-BgiProgress $RunId running "已完成 $($finished.Count)/$($names.Count) 组"
                    }
                }
            }
            foreach ($event in [regex]::Matches($content, ($groupHeader + '→ 开始执行(?:JS脚本|键鼠脚本|地图追踪任务|shell): (?<task>[^\r\n]+)'))) {
                $at = Get-LogEventTime $event $file.Name
                if ($at -gt $lastProgressAt) {
                    $lastProgressAt = $at
                    $activeGroup = $names | Where-Object { $started.ContainsKey($_) -and -not $finished.ContainsKey($_) } | Select-Object -Last 1
                    Write-BgiProgress $RunId running "配置组 $($started.Count)/$($names.Count)：$activeGroup，任务：$($event.Groups['task'].Value)"
                }
            }
            foreach ($errorMatch in [regex]::Matches($content, $errorPattern)) {
                $errorKey = $file.Name + '|' + $errorMatch.Value
                if (-not $scriptErrors.ContainsKey($errorKey)) {
                    $scriptErrors[$errorKey] = $true
                    Write-RunLog 'BGI 记录了一条任务错误，请查看原始日志。' (Get-LogEventTime $errorMatch $file.Name)
                }
            }
            if (-not $taskEndAt) {
                $eventMatch = [regex]::Match($content, ($runnerHeader + '→ "任务结束"'))
                if ($eventMatch.Success) {
                    $taskEndAt = Get-LogEventTime $eventMatch $file.Name
                    Write-RunLog 'BGI 调度任务结束。' $taskEndAt
                }
            }
            $tail[$path] = $content.Substring([Math]::Max(0, $content.Length - 1024))
        }
        if (-not $waitingReminderSent -and $waitingMainUiAt -and $started.Count -eq 0 -and ((Get-Date) - $waitingMainUiAt).TotalMinutes -ge 5) {
            $waitingReminderSent = $true
            Write-RunLog '等待游戏主界面超过 5 分钟，发送一次提醒。'
            Send-BatchNotification "$prefix｜仍在等待进入游戏主界面（已超过 5 分钟），请打开 BGI 挂机监控检查当前画面。"
        }
        if ($taskEndAt) { break }
        $process.Refresh()
        if ($process.HasExited) { throw 'BGI 已退出，未检测到调度结束日志' }
        Start-Sleep -Seconds 10
    }

    if (-not $taskEndAt) { throw '等待调度组结束超时，请检查 BGI 日志' }
    # 等待 TaskRunner 完成清理，再确认全批次结果。
    Start-Sleep -Seconds 3
    if ($started.Count -ne $names.Count -or $finished.Count -ne $names.Count) {
        Close-Bgi $process
        throw "调度流程已结束，开始 $($started.Count)/$($names.Count) 组，结束 $($finished.Count)/$($names.Count) 组，请检查 BGI 日志。"
    }
    $actualOrder = @($names | Sort-Object { $started[$_] })
    if (($actualOrder -join '|') -cne ($names -join '|')) {
        Close-Bgi $process
        throw '检测到配置组实际启动顺序与计划顺序不一致，请检查 BGI 日志。'
    }
    $startAt = if ($taskStartAt) { $taskStartAt } else { $launchAt }
    $duration = Format-Duration ($taskEndAt - $startAt)
    $result = if ($scriptErrors.Count -gt 0) { "流程结束，检测到 $($scriptErrors.Count) 条任务错误" } else { '调度流程结束' }
    Write-RunLog "$result，共 $($finished.Count) 个配置组，耗时 $duration。"
    $details = foreach ($name in $names) {
        "$name $($started[$name].ToString('HH:mm:ss')) → $($finished[$name].ToString('HH:mm:ss'))（$(Format-Duration ($finished[$name] - $started[$name]))）"
    }
    $statistics = $null
    $notificationOk = $false
    $pickLines = @(New-PickNotificationLines -BgiProcessId $roundProcessId -StartedGroups $started -FinishedGroups $finished -EndAt $taskEndAt -Statistics ([ref]$statistics))
    Send-BatchNotification ((@("$prefix｜$result", "开始：$($startAt.ToString('yyyy-MM-dd HH:mm:ss'))", "结束：$($taskEndAt.ToString('yyyy-MM-dd HH:mm:ss'))", "耗时：$duration，共 $($finished.Count) 组") + @($details) + $pickLines) -join [Environment]::NewLine) -Succeeded ([ref]$notificationOk)
    Close-Bgi $process
    Write-RunLog 'BGI 已正常退出，批次日志完成。'
    $outcome = if ($scriptErrors.Count -eq 0 -and $statistics -and $notificationOk) { 'success' } else { 'failed' }
    Save-BgiBatchResult $outcome $startAt (Get-Date) $statistics
    if ($scriptErrors.Count -gt 0) { exit 1 }
}
catch {
    $failureAt = Get-Date
    $reason = $_.Exception.Message
    Write-RunLog "执行失败：$reason" $failureAt
    $startAt = if ($taskStartAt) { $taskStartAt } elseif ($batchStartAt) { $batchStartAt } else { $triggerAt }
    $endAt = if ($taskEndAt) { $taskEndAt } else { $failureAt }
    $incomplete = @($names | Where-Object { -not $finished.ContainsKey($_) })
    $detail = if ($incomplete.Count) { '未结束：' + ($incomplete -join ' → ') } else { "已结束 $($finished.Count)/$($names.Count) 组" }
    $statistics = $null
    $pickLines = @(New-PickNotificationLines -BgiProcessId $roundProcessId -StartedGroups $started -FinishedGroups $finished -EndAt $endAt -Statistics ([ref]$statistics))
    Send-BatchNotification ((@("$prefix｜调度异常", "开始：$($startAt.ToString('yyyy-MM-dd HH:mm:ss'))", "结束：$($endAt.ToString('yyyy-MM-dd HH:mm:ss'))", $detail, "原因：$reason") + $pickLines) -join [Environment]::NewLine)
    Save-BgiBatchResult failed $startAt (Get-Date) $statistics
    exit 1
}
finally {
    if ($locked) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
