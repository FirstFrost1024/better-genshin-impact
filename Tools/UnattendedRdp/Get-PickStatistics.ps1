#requires -Version 5.1

# 根据 BGI 自身的自动拾取日志统计已识别材料，按进程和配置组执行时间过滤。
# 每条拾取记录计一次；这不是游戏背包前后差值，无法确认一次交互获得的多件数量。
function Get-BgiPickStatistics {
    param(
        [Parameter(Mandatory)][int]$BgiProcessId,
        [Parameter(Mandatory)][string]$LogDirectory,
        [Parameter(Mandatory)][string]$CatalogPath,
        [Parameter(Mandatory)][hashtable]$StartedGroups,
        [Parameter(Mandatory)][hashtable]$FinishedGroups,
        [Parameter(Mandatory)][datetime]$EndAt
    )

    $totals = @{}
    $groupTotals = @{}
    $ignored = @{}
    if ($StartedGroups.Count -eq 0) {
        return [pscustomobject]@{ Total = 0; Items = $totals; GroupTotals = $groupTotals; Ignored = $ignored; HasStarted = $false }
    }

    # 背包中的材料、食物和养成道具是可统计的候选，排除调查、传送、观景点等交互。
    $catalog = @{}
    Import-Csv -LiteralPath $CatalogPath -Encoding UTF8 | ForEach-Object {
        if ($_.page -in '材料','食物','养成道具' -and -not [string]::IsNullOrWhiteSpace($_.item_name)) {
            $catalog[$_.item_name] = $true
        }
    }
    if ($catalog.Count -eq 0) { throw '游戏物品目录没有可用的材料信息。' }

    $windows = @(
        foreach ($name in ($StartedGroups.Keys | Sort-Object { $StartedGroups[$_] })) {
            $groupTotals[$name] = 0
            $end = if ($FinishedGroups.ContainsKey($name)) { $FinishedGroups[$name] } else { $EndAt }
            [pscustomobject]@{ Name = $name; Start = [datetime]$StartedGroups[$name]; End = [datetime]$end }
        }
    )
    $firstDay = $windows[0].Start.Date
    $lastDay = $EndAt.Date
    $pattern = '(?m)^\[(?<stamp>\d{2}:\d{2}:\d{2}\.\d{3})\] \[INF\] \[[^\r\n]*:P' + $BgiProcessId + ':T\d+\] BetterGenshinImpact\.GameTask\.AutoPick\.AutoPickTrigger\r?\n交互或拾取："(?<item>[^"\r\n]+)"[ \t]*\r?$'
    $regex = New-Object Text.RegularExpressions.Regex($pattern)
    $total = 0

    # 完成时重新读取完整日志，每条记录只遍历一次，不受实时轮询尾部重复内容影响。
    foreach ($file in (Get-ChildItem -LiteralPath $LogDirectory -Filter 'better-genshin-impact*.log' -File | Sort-Object Name)) {
        $dateMatch = [regex]::Match($file.Name, '^better-genshin-impact([0-9]{8})\.log$')
        if (-not $dateMatch.Success) { continue }
        $day = [datetime]::ParseExact($dateMatch.Groups[1].Value, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture)
        if ($day -lt $firstDay -or $day -gt $lastDay) { continue }

        $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
            try { $content = $reader.ReadToEnd() }
            finally { $reader.Dispose() }
        }
        finally { $stream.Dispose() }

        foreach ($match in $regex.Matches($content)) {
            $at = [datetime]::ParseExact(($dateMatch.Groups[1].Value + ' ' + $match.Groups['stamp'].Value), 'yyyyMMdd HH:mm:ss.fff', [Globalization.CultureInfo]::InvariantCulture)
            $group = $windows | Where-Object { $at -ge $_.Start -and $at -le $_.End } | Select-Object -First 1
            if (-not $group) { continue }
            $name = $match.Groups['item'].Value
            if ($catalog.ContainsKey($name)) {
                $totals[$name] = 1 + [int]$totals[$name]
                $groupTotals[$group.Name] = 1 + [int]$groupTotals[$group.Name]
                $total++
            }
            else {
                $ignored[$name] = 1 + [int]$ignored[$name]
            }
        }
    }

    [pscustomobject]@{ Total = $total; Items = $totals; GroupTotals = $groupTotals; Ignored = $ignored; HasStarted = $true }
}

# 在 QQ 通知中列出拾取总数及数量最多的材料，完整明细写入调度日志。
function New-PickNotificationLines {
    param(
        [int]$BgiProcessId,
        [hashtable]$StartedGroups,
        [hashtable]$FinishedGroups,
        [datetime]$EndAt,
        [ref]$Statistics
    )
    if ($Statistics) { $Statistics.Value = $null }
    if ($BgiProcessId -le 0 -or $StartedGroups.Count -eq 0) {
        return '材料拾取：本次未记录配置组启动，暂无统计。'
    }
    try {
        $stats = Get-BgiPickStatistics -BgiProcessId $BgiProcessId -LogDirectory (Join-Path $root 'log') -CatalogPath (Join-Path $root 'Assets\Model\ItemV2\item.csv') -StartedGroups $StartedGroups -FinishedGroups $FinishedGroups -EndAt $EndAt
        if ($Statistics) { $Statistics.Value = $stats }
        $sorted = @($stats.Items.GetEnumerator() | Sort-Object @{Expression={$_.Value};Descending=$true}, Name)
        $allItems = @($sorted | ForEach-Object { "$($_.Key) ×$($_.Value)" })
        $summary = "材料拾取记录：$($stats.Total) 次，$($stats.Items.Count) 种"
        Write-RunLog $summary
        if ($allItems.Count) { Write-RunLog ('材料拾取明细：' + ($allItems -join '、')) }
        if ($stats.Ignored.Count) {
            $unclassified = @($stats.Ignored.GetEnumerator() | Sort-Object @{Expression={$_.Value};Descending=$true}, Name | ForEach-Object { "$($_.Key) ×$($_.Value)" })
            Write-RunLog ('未计入材料的其他交互或识别名称：' + ($unclassified -join '、'))
        }

        $summary
        if ($allItems.Count) {
            '拾取明细：' + (($allItems | Select-Object -First 20) -join '、')
            if ($allItems.Count -gt 20) { '其余材料明细见本次运行日志。' }
        }
        if ($stats.GroupTotals.Count -gt 1) {
            '分组拾取：' + ((@($stats.GroupTotals.Keys | Sort-Object { $StartedGroups[$_] } | ForEach-Object { "$_ $($stats.GroupTotals[$_]) 次" })) -join '；')
        }
        '数量按 BGI 自动拾取日志统计。'
    }
    catch {
        if ($Statistics) { $Statistics.Value = $null }
        Write-RunLog ('采集统计失败：' + $_.Exception.Message)
        '材料拾取：统计暂不可用，请查看运行日志。'
    }
}
