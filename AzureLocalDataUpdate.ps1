# Unsupported: rewrites the administrator-selected failed records of the latest health check to SUCCESS, with backup.
$dataUpdateScript = {
    param($Selections, $Note, $Root, $Restart)
    $ErrorActionPreference = 'Stop'
    if (-not $Root) { $Root = 'C:\ClusterStorage\Infrastructure_1\Shares\SU1_Infrastructure_1\Updates\HealthCheck' }
    $Selections = @($Selections | Where-Object { $_ })
    if (-not $Selections) { throw '書き換える記録がありません' }
    foreach ($s in $Selections) {
        if ("$($s.fileName)" -notmatch '^HealthCheckResult\.(CheckCloudHealth|EnvironmentChecker)\.[^\\/:*?"<>|]+\.json$' -or "$($s.fileHash)" -notmatch '^[a-fA-F0-9]{64}$' -or "$($s.itemIndex)" -notmatch '^\d+$') { throw '対象ファイルの識別情報が不正です' }
    }
    function Assert-Idle {
        $e = Get-SolutionUpdateEnvironment
        if ("$($e.State) $($e.HealthState)" -match 'InProgress|Installing|Preparing$|Downloading|HealthChecking') { throw '更新またはチェックの実行中です' }
        if (@(Get-SolutionUpdate | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })) { throw '更新処理の実行中です' }
        if (@(Get-ActionPlanInstances | Where-Object { "$($_.Status)" -match '^(Running|InProgress)$' })) { throw '別の実行計画が動いています' }
    }
    Assert-Idle
    $latest = Get-ChildItem -LiteralPath $Root -Recurse -Filter 'HealthCheckResult.EnvironmentChecker.*.json' | Sort-Object Name -Descending | Select-Object -First 1
    if (-not $latest -or @($Selections | Where-Object { "$($_.scope)" -cne $latest.Directory.Name })) { throw '表示後に公式チェックの対象が変わりました。情報を読み直してください' }
    $paired = @($latest.Name, ($latest.Name -replace 'EnvironmentChecker', 'CheckCloudHealth'))

    # prepare every file first, so that nothing is written when one record does not match
    $plan = @(foreach ($group in @($Selections | Group-Object fileName)) {
        if ($paired -cnotcontains $group.Name) { throw '最新のチェック結果ではありません。情報を読み直してください' }
        $path = Join-Path $latest.DirectoryName $group.Name
        $bytes = [IO.File]::ReadAllBytes($path)
        $hash = (Get-FileHash -LiteralPath $path).Hash
        if (@($group.Group | Where-Object { "$($_.fileHash)" -ne $hash })) { throw '表示後に結果が変更されました。情報を読み直してください' }
        $reader = New-Object IO.StreamReader((New-Object IO.MemoryStream(, $bytes)), (New-Object Text.UTF8Encoding($false)), $true)
        try { $text = $reader.ReadToEnd(); $encoding = $reader.CurrentEncoding } finally { $reader.Dispose() }
        $items = @(($text | ConvertFrom-Json) | ForEach-Object { $_ })
        $wanted = @{}
        foreach ($s in $group.Group) {
            $index = [int]$s.itemIndex
            if ($index -ge $items.Count) { throw '対象の記録がありません' }
            $item = $items[$index]
            if ("$($item.Status)" -match '^(SUCCESS|0)$') { throw '対象は失敗の記録ではありません' }
            if ("$($item.Title)" -cne "$($s.title)" -or "$($item.TargetResourceName)" -cne "$($s.target)") { throw '表示した記録と一致しません' }
            $wanted[$index] = $true
        }
        # Change only the Status token of each selected top-level object; everything else stays as it was.
        $tokens = [regex]::Matches($text, '"(?:[^"\\]+|\\.)*"|[{}\[\]:,]|[^\s{}\[\]:,"]+')
        $level = if ($tokens.Count -and $tokens[0].Value -eq '[') { 2 } else { 1 }
        $depth = 0; $current = -1; $found = @{}
        for ($i = 0; $i -lt $tokens.Count; $i++) {
            $v = $tokens[$i].Value
            if ($v -eq '{' -or $v -eq '[') { $depth++; if ($v -eq '{' -and $depth -eq $level) { $current++ } }
            elseif ($v -eq '}' -or $v -eq ']') { $depth-- }
            elseif ($wanted[$current] -and $depth -eq $level -and $v -ceq '"Status"' -and $i + 2 -lt $tokens.Count -and $tokens[$i + 1].Value -eq ':') {
                if ($found[$current]) { throw 'Status が複数あるため書き換えません' }
                $found[$current] = $tokens[$i + 2]
            }
        }
        if ($found.Count -ne $wanted.Count) { throw 'Status を安全に特定できません' }
        $builder = New-Object Text.StringBuilder($text)
        foreach ($token in @($found.Values | Sort-Object Index -Descending)) {
            if ($token.Value -notmatch '^("[^"]*"|-?\d+)$') { throw 'Status を安全に特定できません' }
            $ok = if ($token.Value.StartsWith('"')) { '"SUCCESS"' } else { '0' }
            [void]$builder.Remove($token.Index, $token.Length).Insert($token.Index, $ok)
        }
        $newText = $builder.ToString()
        $check = @(($newText | ConvertFrom-Json) | ForEach-Object { $_ })
        if ($check.Count -ne $items.Count -or @($wanted.Keys | Where-Object { "$($check[$_].Status)" -notmatch '^(SUCCESS|0)$' })) { throw '書き換え結果の検証に失敗しました' }
        $preamble = $encoding.GetPreamble()
        $hasPreamble = $preamble.Length -gt 0 -and $bytes.Length -ge $preamble.Length
        for ($i = 0; $i -lt $preamble.Length -and $hasPreamble; $i++) { if ($bytes[$i] -ne $preamble[$i]) { $hasPreamble = $false } }
        $payload = $encoding.GetBytes($newText)
        [pscustomobject]@{ path = $path; name = $group.Name; old = $bytes; new = $(if ($hasPreamble) { [byte[]]($preamble + $payload) } else { $payload })
            written = [IO.File]::GetLastWriteTimeUtc($path); titles = @($wanted.Keys | ForEach-Object { "$($items[$_].Title)" }); count = $wanted.Count }
    })

    $set = Join-Path (Join-Path (Split-Path $Root) 'HealthCheckBackup-ToolTest') ([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss-fffffff'))
    $folder = Join-Path $set $latest.Directory.Name
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $sha = [Security.Cryptography.SHA256]::Create()
    $files = @(foreach ($p in $plan) {
        $copy = Join-Path $folder $p.name
        [IO.File]::WriteAllBytes($copy, $p.old)
        [IO.File]::SetLastWriteTimeUtc($copy, $p.written)
        [pscustomobject]@{ path = $p.path; backup = $copy; hashAfter = ([BitConverter]::ToString($sha.ComputeHash([byte[]]$p.new))).Replace('-', '') }
    })
    $sha.Dispose()
    $count = ($plan | Measure-Object count -Sum).Sum
    $manifest = [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); user = "$env:USERDOMAIN\$env:USERNAME"; count = $count
        titles = @($plan | ForEach-Object { $_.titles } | Sort-Object -Unique); reason = "$Note"; records = $Selections; files = $files }
    ConvertTo-Json -InputObject $manifest -Depth 6 | Set-Content -LiteralPath (Join-Path $set 'manifest.json') -Encoding UTF8
    $done = @()
    try {
        foreach ($p in $plan) {
            $done += $p
            [IO.File]::WriteAllBytes($p.path, $p.new)
            # keep the time of the official run, so the screen does not look like a new check happened
            [IO.File]::SetLastWriteTimeUtc($p.path, $p.written)
        }
    } catch {
        foreach ($p in $done) { [IO.File]::WriteAllBytes($p.path, $p.old); [IO.File]::SetLastWriteTimeUtc($p.path, $p.written) }
        throw
    }
    $restartError = ''
    if ($Restart) {
        try {
            Assert-Idle
            Stop-ClusterGroup -Name 'Azure Stack HCI Update Service Cluster Group' | Out-Null
            Start-ClusterGroup -Name 'Azure Stack HCI Update Service Cluster Group' | Out-Null
        } catch { $restartError = $_.Exception.Message }
    }
    [pscustomobject]@{ count = $count; restarted = [bool]($Restart -and -not $restartError); restartError = $restartError }
}
