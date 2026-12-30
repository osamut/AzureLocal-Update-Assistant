# Background tasks used by AzureLocalCollectorServer.ps1: individual re-check, live view and update actions.
# Every task runs in its own runspace so the web page stays responsive.

. (Join-Path $PSScriptRoot 'AzureLocalDataUpdate.ps1')
. (Join-Path $PSScriptRoot 'AzureLocalMoreProbes.ps1')

# Read-only: how far the running official health check has got, compared with the previous run.
$progressScript = {
    $ErrorActionPreference = 'Stop'
    $plans = @(Get-ActionPlanInstances | Where-Object { "$($_.ActionPlanName)" -match 'Update readiness' } | Sort-Object StartDateTime -Descending)
    $run = @($plans | Where-Object { "$($_.Status)" -match '^(Running|InProgress)$' })[0]
    if (-not $run) { return [pscustomobject]@{ running = $false } }
    function Read-Steps($plan) {
        [xml]$xml = $plan.ProgressAsXml
        $all = @($xml.SelectNodes('//Step'))
        $areas = @($all | Where-Object { $_.GetAttribute('Name') -eq 'UpdateReadines Cloud Health' -or ($_.GetAttribute('FullStepIndex') -match '^\d+\.\d+$' -and $_.GetAttribute('Name') -ne 'Check Update readiness') })
        if (-not $areas) { $areas = @($all | Where-Object { -not $_.SelectSingleNode('.//Step') }) }
        foreach ($step in $areas) {
            $from = $step.GetAttribute('StartTimeUtc'); $to = $step.GetAttribute('EndTimeUtc')
            $minutes = if ($from -and $to) { [math]::Round(([datetimeoffset]$to - [datetimeoffset]$from).TotalMinutes, 1) } elseif ($from) { [math]::Round(([datetimeoffset]::UtcNow - [datetimeoffset]$from).TotalMinutes, 1) } else { 0 }
            [pscustomobject]@{ name = $step.GetAttribute('Name'); status = $step.GetAttribute('Status'); minutes = $minutes }
        }
    }
    $steps = @(Read-Steps $run)
    $previous = @($plans | Where-Object { "$($_.Status)" -eq 'Completed' -and "$($_.ActionPlanName)" -eq "$($run.ActionPlanName)" })[0]
    $before = @{}
    if ($previous) { foreach ($step in @(Read-Steps $previous)) { $before[$step.name] = $step.minutes } }
    $eta = 0
    foreach ($step in $steps) {
        $usual = [double]$before[$step.name]
        $step | Add-Member -NotePropertyName usual -NotePropertyValue $usual
        if (-not $step.status) { $eta += $usual } elseif ($step.status -eq 'InProgress') { $eta += [math]::Max(0, $usual - $step.minutes) }
    }
    $start = [datetime]::SpecifyKind($run.StartDateTime, 'Utc')
    $records = 0; $usualRecords = 0
    try {
        $files = @(Get-ChildItem 'C:\ClusterStorage\Infrastructure_1\Shares\SU1_Infrastructure_1\Updates\HealthCheck' -Recurse -Filter 'HealthCheckResult.*.json')
        $count = { param($list) $n = 0; foreach ($f in $list) { try { $d = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json; $n += @($d | ForEach-Object { $_ }).Count } catch {} }; $n }
        $current = @($files | Where-Object { $_.LastWriteTimeUtc -ge $start })
        $records = & $count $current
        $folder = if ($current) { $current[0].DirectoryName } else { @($files | Where-Object { $_.Directory.Name -eq 'System' })[0].DirectoryName }
        $old = @($files | Where-Object { $_.DirectoryName -eq $folder -and $_.LastWriteTimeUtc -lt $start } | Sort-Object Name)
        $usualRecords = & $count @($old | Group-Object { ($_.Name -split '\.')[1] } | ForEach-Object { $_.Group[-1] })
    } catch {}
    [pscustomobject]@{
        running = $true; name = "$($run.ActionPlanName)"; startUtc = $start.ToString('o')
        elapsed = [math]::Round(([datetime]::UtcNow - $start).TotalMinutes, 0); eta = [math]::Ceiling($eta); steps = $steps
        total = $steps.Count; done = @($steps | Where-Object { $_.status -and $_.status -ne 'InProgress' }).Count
        records = $records; usualRecords = $usualRecords
    }
}

# TEST LABS ONLY, unsupported: marks failed entries as passed only where the tool's own re-check passed, with backup and restore.
$overrideScript = {
    param($Action, $Version, $Restart, $Rules, $Root)
    $ErrorActionPreference = 'Stop'
    if (-not $Root) { $Root = 'C:\ClusterStorage\Infrastructure_1\Shares\SU1_Infrastructure_1\Updates\HealthCheck' }
    $backupRoot = Join-Path (Split-Path $Root) 'HealthCheckBackup-ToolTest'
    $active = 'InProgress|Installing|Preparing$|Downloading|HealthChecking'
    $environment = Get-SolutionUpdateEnvironment
    if ("$($environment.State) $($environment.HealthState)" -match $active) { throw "実行しません: 環境で処理が実行中です ($($environment.State) / $($environment.HealthState))" }
    if (@(Get-SolutionUpdate | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })) { throw '実行しません: 更新の処理が実行中です' }
    if (@(Get-ActionPlanInstances | Where-Object { "$($_.Status)" -match '^(Running|InProgress)$' })) { throw '実行しません: 別の処理（実行計画）が動いています' }
    function Read-State {
        $e = Get-SolutionUpdateEnvironment
        $u = @(Get-SolutionUpdate | Where-Object { "$($_.Version)" -eq $Version })[0]
        "環境の判定 $($e.HealthState)" + $(if ($u) { " / 更新 $($u.State)（$($u.HealthState)）" })
    }
    $before = Read-State
    $changed = @(); $count = 0
    if ($Action -eq 'apply') {
        if (-not @($Rules | Where-Object { $_.ok })) { throw '再確認で OK の項目がありません。先に「再確認する」を実行してください' }
        # A failed entry qualifies only if its check item passed a re-check made after the result file was written.
        function Test-Rechecked($title, $target, $written) {
            $rule = @($Rules | Where-Object { $title -match $_.match })[0]
            if (-not $rule -or -not $rule.ok -or [datetimeoffset]$rule.atUtc -le [datetimeoffset]$written) { return $false }
            return ($target -notmatch '^https?://' -or @($rule.urls) -contains $target)
        }
        function Read-Text($token) { if ($token) { [regex]::Unescape($token.Value.Trim('"')) } else { '' } }
        # Changes only the text of the failed Status values, so everything else stays byte-for-byte.
        function Edit-Result($text, $written) {
            $tokens = [regex]::Matches($text, '"(?:[^"\\]+|\\.)*"|[{}\[\]:,]|[^\s{}\[\]:,"]+')
            $level = if ($tokens.Count -and $tokens[0].Value -eq '[') { 2 } else { 1 }
            $depth = 0; $item = @{}; $edits = New-Object System.Collections.ArrayList; $titles = @()
            for ($i = 0; $i -lt $tokens.Count; $i++) {
                $v = $tokens[$i].Value
                if ($v -eq '{' -or $v -eq '[') { $depth++; if ($depth -eq $level) { $item = @{} } }
                elseif ($v -eq '}' -or $v -eq ']') {
                    if ($depth -eq $level -and $item.Status -and $item.Status.Value.Trim('"') -notmatch '^(SUCCESS|0)$' -and "$($item.Severity.Value)".Trim('"') -match '^(CRITICAL|WARNING|2|1)$' -and (Test-Rechecked (Read-Text $item.Title) (Read-Text $item.TargetResourceName) $written)) {
                        [void]$edits.Add($item.Status)
                        $titles += Read-Text $item.Title
                    }
                    $depth--
                }
                elseif ($depth -eq $level -and $v -cmatch '^"(Status|Severity|Title|TargetResourceName)"$' -and $i + 2 -lt $tokens.Count -and $tokens[$i + 1].Value -eq ':') { $item[$v.Trim('"')] = $tokens[$i + 2]; $i += 1 }
            }
            $builder = New-Object Text.StringBuilder($text)
            for ($k = $edits.Count - 1; $k -ge 0; $k--) {
                $token = $edits[$k]; $ok = if ($token.Value.StartsWith('"')) { '"SUCCESS"' } else { '0' }
                [void]$builder.Remove($token.Index, $token.Length).Insert($token.Index, $ok)
            }
            [pscustomobject]@{ text = $builder.ToString(); hits = $edits.Count; titles = $titles }
        }
        $folders = @('System'); if ($Version -match '^[\d\.]+$') { $folders += "Solution$Version" }
        $plan = @()
        foreach ($folder in $folders) {
            $path = Join-Path $Root $folder
            if (-not (Test-Path -LiteralPath $path)) { continue }
            foreach ($kind in 'CheckCloudHealth', 'EnvironmentChecker') {
                $file = Get-ChildItem -LiteralPath $path -Filter "HealthCheckResult.$kind.*.json" | Sort-Object Name | Select-Object -Last 1
                if (-not $file) { continue }
                # the service writes UTF-16; keep whatever encoding the file has
                $reader = New-Object IO.StreamReader($file.FullName, (New-Object Text.UTF8Encoding($false)), $true)
                $raw = $reader.ReadToEnd(); $encoding = $reader.CurrentEncoding; $reader.Dispose()
                $edit = Edit-Result $raw $file.LastWriteTimeUtc
                if ($edit.hits) {
                    $null = $edit.text | ConvertFrom-Json
                    $plan += [pscustomobject]@{ file = $file; folder = $folder; encoding = $encoding; text = $edit.text }
                    $count += $edit.hits; $changed += $edit.titles
                }
            }
        }
        if (-not $count) { throw '書き換える項目がありません（再確認で OK になった重大・警告の失敗が、対象です）' }
        $set = Join-Path $backupRoot ([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss'))
        $entries = @(foreach ($p in $plan) {
            $copy = Join-Path (Join-Path $set $p.folder) $p.file.Name
            New-Item -ItemType Directory -Path (Split-Path $copy) -Force | Out-Null
            Copy-Item -LiteralPath $p.file.FullName -Destination $copy
            [pscustomobject]@{ path = $p.file.FullName; backup = $copy; hashAfter = '' }
        })
        for ($i = 0; $i -lt $plan.Count; $i++) {
            $written = $plan[$i].file.LastWriteTimeUtc
            [IO.File]::WriteAllText($plan[$i].file.FullName, $plan[$i].text, $plan[$i].encoding)
            # keep the time of the official run, so the screen does not look like a new check happened
            [IO.File]::SetLastWriteTimeUtc($plan[$i].file.FullName, $written)
            $entries[$i].hashAfter = (Get-FileHash -LiteralPath $plan[$i].file.FullName).Hash
        }
        $manifest = [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); user = "$env:USERDOMAIN\$env:USERNAME"; count = $count; titles = @($changed | Sort-Object -Unique); rechecks = @($Rules | Where-Object { $_.ok }); files = $entries }
        ConvertTo-Json -InputObject $manifest -Depth 5 | Set-Content -LiteralPath (Join-Path $set 'manifest.json') -Encoding UTF8
    } else {
        $sets = @(Get-ChildItem -LiteralPath $backupRoot -Recurse -Filter manifest.json -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)
        if (-not $sets) { throw '元に戻すバックアップがありません' }
        # newest first, so that stacked rewrites unwind to the original
        foreach ($m in $sets) {
            $manifest = Get-Content -LiteralPath $m.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $entries = @($manifest.files)
            $conflict = @($entries | Where-Object { -not (Test-Path -LiteralPath $_.path) -or -not (Test-Path -LiteralPath $_.backup) -or (Get-FileHash -LiteralPath $_.path).Hash -ne $_.hashAfter })
            if ($conflict.Count) { continue }
            foreach ($entry in $entries) { Copy-Item -LiteralPath $entry.backup -Destination $entry.path -Force; $count++ }
            Rename-Item -LiteralPath $m.FullName -NewName 'manifest.restored.json'
        }
        if (-not $count) { throw '結果ファイルが変更されているため、バックアップを自動では戻せません。バックアップは保持されています' }
    }
    if ($Restart) {
        $group = 'Azure Stack HCI Update Service Cluster Group'
        Stop-ClusterGroup -Name $group | Out-Null
        Start-ClusterGroup -Name $group | Out-Null
    }
    $after = ''
    foreach ($try in 1..18) { Start-Sleep -Seconds 10; try { $after = Read-State; break } catch { $after = "確認できませんでした: $($_.Exception.Message)" } }
    [pscustomobject]@{ action = $Action; count = $count; before = $before; after = $after; restarted = [bool]$Restart }
}
$taskWorker = {
    param($Name, $Arguments, $Nodes, $Credential, $TestTasks, $ProgressText, $OverrideText, $DataUpdateText, $MoreProbeText)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if ($TestTasks) { return (& $TestTasks $Name $Arguments) }

    function Open-Node($node) {
        $open = @{ ComputerName = $node }
        if ($Credential) { $open.Credential = $Credential }
        New-PSSession @open
    }
    function Open-AnyNode {
        $problems = @()
        foreach ($node in $Nodes) { try { return (Open-Node $node) } catch { $problems += "${node}: $($_.Exception.Message)" } }
        throw ($problems -join ' / ')
    }

    if ($Name -eq 'datawrite') {
        $session = Open-AnyNode
        try {
            return (Invoke-Command -Session $session -ScriptBlock ([scriptblock]::Create($DataUpdateText)) -ArgumentList @($Arguments.selections), "$($Arguments.note)", $null, ([bool]$Arguments.restartService) | Select-Object count, restarted, restartError)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
    }

    if ($Name -eq 'recheck') {
        # Read-only probes, executed on every node directly (no second hop).
        $probe = {
            param($Probe, $Urls)
            $ProgressPreference = 'SilentlyContinue'
            function Row($ok, $detail, $total = 0, $free = 0) { [pscustomobject]@{ node = $env:COMPUTERNAME; ok = $ok; detail = "$detail"; total = $total; free = $free } }
            function Judge($bad, $good) { $bad = @($bad | Where-Object { $_ }); if ($bad.Count) { Row $false ($bad -join ' / ') } else { Row $true $good } }
            try {
                switch ($Probe) {
                    'physicaldisk' { $all = @(Get-PhysicalDisk); Judge ($all | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' -or "$($_.OperationalStatus)" -notmatch 'OK' } | ForEach-Object { "$($_.FriendlyName) $($_.HealthStatus)/$($_.OperationalStatus)" }) "$($all.Count) 台すべて Healthy / OK" }
                    'pool' { $all = @(Get-StoragePool -IsPrimordial $false); Judge ($all | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' -or $_.IsReadOnly } | ForEach-Object { "$($_.FriendlyName) $($_.HealthStatus) readOnly=$($_.IsReadOnly)" }) "$($all.Count) 個が Healthy" }
                    'vdisk' { $all = @(Get-VirtualDisk); Judge ($all | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' -or "$($_.OperationalStatus)" -ne 'OK' } | ForEach-Object { "$($_.FriendlyName) $($_.HealthStatus)/$($_.OperationalStatus)" }) "$($all.Count) 個すべて Healthy / OK" }
                    'volume' { $all = @(Get-Volume | Where-Object { "$($_.FileSystem)" -match 'ReFS|CSVFS' }); Judge ($all | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' } | ForEach-Object { "$($_.FileSystemLabel) $($_.HealthStatus)" }) "$($all.Count) 個が Healthy" }
                    'csv' { $all = @(Get-ClusterSharedVolume); Judge ($all | Where-Object { "$($_.State)" -ne 'Online' } | ForEach-Object { "$($_.Name) $($_.State)" }) "$($all.Count) 個が Online" }
                    'storagejob' { Judge (Get-StorageJob | Where-Object { $_.Name -match 'Repair|Regeneration' -and "$($_.JobState)" -ne 'Completed' } | ForEach-Object { "$($_.Name) $($_.JobState) $($_.PercentComplete)%" }) '修復・再生成ジョブはありません' }
                    'subsystem' {
                        $bad = @(Get-StorageSubSystem -FriendlyName 'Cluster*' | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' } | ForEach-Object { "$($_.FriendlyName) $($_.HealthStatus)" })
                        if (-not $bad) { Row $true 'Healthy' }
                        else {
                            $faults = @(Get-HealthFault -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Reason)（対処: $($_.RecommendedActions -join ' ')）" })
                            $note = if ($faults) { '出ている通知: ' + ($faults -join ' / ') } else { '出ている通知はありません。Get-StorageSubSystem で確認してください' }
                            Row $false "$($bad -join ' / ')。$note"
                        }
                    }
                    'node' { $all = @(Get-ClusterNode); Judge ($all | Where-Object { "$($_.State)" -ne 'Up' } | ForEach-Object { "$($_.Name) $($_.State)" }) "$($all.Count) ノードが Up" }
                    'reboot' { $v = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\Interface' -Name ServicingInProgress -ErrorAction SilentlyContinue; if ($v -eq 1) { Row $false 'ServicingInProgress = 1（更新処理の途中）' } else { Row $true '処理中の更新はありません' } }
                    'persist' { $v = (Get-Cluster).IgnorePersistentStateOnStartup; Row ($v -eq 0) "IgnorePersistentStateOnStartup = $v" }
                    'faults' { Judge (Get-HealthFault -ErrorAction SilentlyContinue | Where-Object { $_.FaultType -notmatch 'UpdateAvailable|UpdateFailure' } | ForEach-Object { "$($_.PerceivedSeverity): $($_.Reason)" }) 'アクティブな障害はありません' }
                    'memory' {
                        $os = Get-CimInstance Win32_OperatingSystem
                        Row $true '' ($os.TotalVisibleMemorySize / 1MB) ($os.FreePhysicalMemory / 1MB)
                    }
                    'drive' { $free = (Get-PSDrive C).Free / 1GB; Row ($free -ge 30) ('C: の空き {0:N0} GB（基準 30 GB）' -f $free) }
                    'dns' { $domain = (Get-CimInstance Win32_ComputerSystem).Domain; Judge (@('microsoft.com', $domain) | Where-Object { -not (Resolve-DnsName $_ -ErrorAction SilentlyContinue) } | ForEach-Object { "$_ を解決できません" }) "microsoft.com と $domain を解決できました" }
                    'intent' { $all = @(Get-NetIntentStatus -ErrorAction Stop); Judge ($all | Where-Object { "$($_.ConfigurationStatus)" -ne 'Success' } | ForEach-Object { "$($_.IntentName) $($_.Host) $($_.ConfigurationStatus)" }) "$($all.Count) 件が Success" }
                    'proxy' { Row $true ((netsh winhttp show proxy | Where-Object { $_.Trim() }) -join ' ') }
                    'sdn' {
                        $flag = (Get-Cluster | Get-ClusterParameter -Name FCNCInstallFlag -ErrorAction SilentlyContinue).Value
                        $groups = @(Get-ClusterGroup | Where-Object { $_.Name -match '^(ApiService|ControllerService|FnmService|FirewallService|GatewayManager|SlbManagerService|ServiceInsertion|VSwitchService)$' })
                        if ("$flag" -eq '1') { $bad = @($groups | Where-Object { "$($_.State)" -ne 'Online' }); Row ($groups.Count -gt 0 -and $bad.Count -eq 0) "FCNCInstallFlag=1、クラスター型サービス $($groups.Count) 個（停止 $($bad.Count)）" }
                        else { Row $true 'クラスター型 SDN は未導入（対象外）' }
                    }
                    'url' {
                        foreach ($url in $Urls) {
                            $ok = $false; $last = ''
                            foreach ($try in 1..3) { try { Invoke-WebRequest $url -UseBasicParsing -TimeoutSec 20 | Out-Null; $ok = $true; break } catch { if ($_.Exception.Response) { $ok = $true; break } else { $last = $_.Exception.Message } } }
                            Row $ok $(if ($ok) { "$url 応答あり" } else { "$url : $last" })
                        }
                    }
                    default { Row $false "この項目の個別確認はありません: $Probe" }
                }
            } catch { Row $false "確認できませんでした: $($_.Exception.Message)" }
        }
        $rows = @(); $problems = @(); $reached = 0
        # A record of one node is re-checked on that node only. Checks that compare nodes always need all of them.
        $compare = 'memory', 'x-cauplugin-same', 'x-causcript-same', 'x-wusource', 'x-vlan', 'x-nic', 'x-nicdriver', 'x-modules', 'x-components'
        $only = if ("$($Arguments.probe)" -notin $compare) { ("$($Arguments.node)" -split '\.')[0] } else { '' }
        $targets = @($Nodes | Where-Object { $only -and ("$_" -split '\.')[0] -eq $only })
        if (-not $targets) { $targets = @($Nodes) }
        foreach ($node in $targets) {
            $session = $null
            try {
                $session = Open-Node $node
                if ("$($Arguments.probe)" -like 'x-*') { $rows += @(Invoke-Command -Session $session -ScriptBlock ([scriptblock]::Create($MoreProbeText)) -ArgumentList $Arguments.probe, @($Arguments.titles) | Select-Object node, ok, detail, total, free, unknown, value, warn) }
                else { $rows += @(Invoke-Command -Session $session -ScriptBlock $probe -ArgumentList $Arguments.probe, @($Arguments.urls) | Select-Object node, ok, detail, total, free) }
                $reached++
            } catch { $problems += "${node}: $($_.Exception.Message)" }
            finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
        }
        if (-not $reached) { throw ($problems -join ' / ') }
        if ($only -and @($rows | Where-Object { $_.node -eq $only })) { $rows = @($rows | Where-Object { $_.node -eq $only }) }
        if ($Arguments.probe -eq 'memory') {
            # Same idea as the official check, but applied to any node count (the official one always passes below 3 nodes).
            $sum = ($rows | Measure-Object -Property free -Sum).Sum
            foreach ($row in $rows) {
                if ($row.total -gt 0) {
                    $others = $sum - $row.free
                    $row.ok = ($others -ge $row.total)
                    $row.detail = 'このノードの搭載 {0:N0} GB に対し、他ノードの空き {1:N0} GB（ツール独自の目安）' -f $row.total, $others
                }
            }
        }
        # values that must be identical on every node
        $values = @($rows | Where-Object { $_.value } | ForEach-Object { $_.value } | Sort-Object -Unique)
        if ($values.Count -gt 1) { foreach ($row in @($rows | Where-Object { $_.value -and -not $_.unknown })) { $row.ok = $false; $row.detail = "ノード間で内容が違います。$($row.detail)" } }
        return [pscustomobject]@{ rows = $rows; complete = ($reached -eq $targets.Count); problems = $problems }
    }

    if ($Name -eq 'live') {
        $session = Open-AnyNode
        try {
            $live = (Invoke-Command -Session $session -ScriptBlock {
                $errors = @()
                function Try-Get($label, $block) { try { @(& $block) } catch { $script:errors += "${label}: $($_.Exception.Message)"; @() } }
                $nodes = Try-Get 'nodes' { Get-ClusterNode | ForEach-Object { [pscustomobject]@{ name = "$($_.Name)"; state = "$($_.State)"; drain = "$($_.DrainStatus)"; status = "$($_.StatusInformation)" } } }
                $groups = Try-Get 'groups' { Get-ClusterGroup | ForEach-Object { [pscustomobject]@{ name = "$($_.Name)"; type = "$($_.GroupType)"; owner = "$($_.OwnerNode)"; state = "$($_.State)" } } }
                $disks = Try-Get 'vdisks' { Get-VirtualDisk | ForEach-Object { [pscustomobject]@{ name = "$($_.FriendlyName)"; health = "$($_.HealthStatus)"; op = "$($_.OperationalStatus -join ',')" } } }
                $csv = Try-Get 'csv' { Get-ClusterSharedVolume | ForEach-Object { [pscustomobject]@{ name = "$($_.Name)"; owner = "$($_.OwnerNode)"; state = "$($_.State)" } } }
                $jobs = Try-Get 'jobs' { Get-StorageJob | Where-Object { "$($_.JobState)" -ne 'Completed' } | ForEach-Object { [pscustomobject]@{ name = "$($_.Name)"; state = "$($_.JobState)"; percent = [int]$_.PercentComplete } } }
                $disksPerNode = Try-Get 'physical' { Get-StorageNode -ErrorAction Stop | Sort-Object Name -Unique | ForEach-Object { $n = $_; $pd = @($n | Get-PhysicalDisk -PhysicallyConnected -ErrorAction SilentlyContinue); [pscustomobject]@{ node = ("$($n.Name)" -split '\.')[0]; total = $pd.Count; unhealthy = @($pd | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' }).Count } } }
                [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); from = $env:COMPUTERNAME; nodes = $nodes; groups = $groups; vdisks = $disks; csv = $csv; jobs = $jobs; physical = $disksPerNode; errors = $errors }
            } | Select-Object atUtc, from, nodes, groups, vdisks, csv, jobs, physical, errors)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
        # "Pending" only says that a role is changing. Ask each node whether it is live migrating a VM, and where to.
        $migrations = @()
        if (@($live.groups | Where-Object { $_.type -eq 'VirtualMachine' -and $_.state -eq 'Pending' })) {
            # all nodes at once, so this stays quick with many nodes
            $open = @{ ComputerName = $Nodes; ErrorAction = 'SilentlyContinue' }
            if ($Credential) { $open.Credential = $Credential }
            $migrations = @(Invoke-Command @open -ScriptBlock {
                foreach ($job in @(Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_MigrationJob -ErrorAction SilentlyContinue | Where-Object { $_.JobState -in 3, 4 })) {
                    $vm = Get-VM -Id $job.VirtualSystemName -ErrorAction SilentlyContinue
                    if ($vm) { [pscustomobject]@{ vm = "$($vm.Name)"; from = $env:COMPUTERNAME; to = "$($job.DestinationHost)"; percent = [int]$job.PercentComplete } }
                }
            } | Select-Object vm, from, to, percent)
        }
        return ($live | Add-Member -NotePropertyName migrations -NotePropertyValue @($migrations) -PassThru)
    }

    if ($Name -eq 'run') {
        $session = Open-AnyNode
        try {
            return (Invoke-Command -Session $session -ArgumentList "$($Arguments.version)" -ScriptBlock {
                param($Version)
                $ErrorActionPreference = 'Stop'
                $updates = @(Get-SolutionUpdate | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking|InstallationFailed|PreparationFailed)$' -or "$($_.Version)" -eq $Version } | ForEach-Object {
                    $u = $_; $run = @($u | Get-SolutionUpdateRun | Sort-Object TimeStarted -Descending)[0]
                    $steps = New-Object System.Collections.ArrayList
                    function Walk($step, $depth) { if (-not $step -or $depth -gt 6) { return }; if ($depth -gt 0 -and $steps.Count -lt 300) { [void]$steps.Add([pscustomobject]@{ depth = $depth; name = "$($step.Name)".Trim(); status = "$($step.Status)"; error = "$($step.ErrorMessage)" }) }; if ($depth -lt 2 -or "$($step.Status)" -match 'InProgress|Error|Fail' -or "$($step.Name)".Trim() -match '^(Start applicable update|Update cluster|Perform update)$') { foreach ($c in @($step.Steps)) { Walk $c ($depth + 1) } } }
                    if ($run) { Walk $run.Progress 0 }
                    $startUtc = ''
                    if ($run -and $run.TimeStarted) { $from = $run.TimeStarted; if ("$($from.Kind)" -eq 'Local') { $from = $from.ToUniversalTime() }; $startUtc = $from.ToString('s') + 'Z' }
                    [pscustomobject]@{ name = "$($u.DisplayName)"; version = "$($u.Version)"; state = "$($u.State)"; runState = "$($run.State)"; startUtc = $startUtc; steps = @($steps) }
                })
                if ($Version -and -not $updates) { throw '更新の情報を取得できませんでした' }
                [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); from = $env:COMPUTERNAME; updates = $updates }
            } | Select-Object atUtc, from, updates)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
    }
    if ($Name -eq 'progress' -or $Name -eq 'override') {
        $session = Open-AnyNode
        try {
            if ($Name -eq 'progress') { return (Invoke-Command -Session $session -ScriptBlock ([scriptblock]::Create($ProgressText)) | Select-Object running, name, startUtc, elapsed, eta, steps, total, done, records, usualRecords) }
            return (Invoke-Command -Session $session -ScriptBlock ([scriptblock]::Create($OverrideText)) -ArgumentList $Arguments.action, $Arguments.version, ([bool]$Arguments.restartService), @($Arguments.rules) | Select-Object action, count, before, after, restarted)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
    }
    if ($Name -eq 'recover') {
        # Read only. Every node is asked directly, so no credential has to be passed on between nodes.
        $recoverProbe = {
            $ErrorActionPreference = 'Stop'
            $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
            $report = $null; $reportError = ''
            try {
                $file = Get-ChildItem C:\Windows\Cluster\Reports -Filter 'CauReport-*.xml' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
                if ($file) {
                    [xml]$x = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
                    $z = 'http://schemas.microsoft.com/2003/10/Serialization/'
                    $ids = @{}; foreach ($e in $x.SelectNodes('//*')) { $id = $e.GetAttribute('Id', $z); if ($id) { $ids[$id] = $e } }
                    function Value($parent, $name) {
                        $e = $parent.SelectSingleNode("*[local-name()='$name']"); if (-not $e) { return '' }
                        $ref = $e.GetAttribute('Ref', $z); if ($ref -and $ids[$ref]) { $e = $ids[$ref] }
                        $text = (@($e.SelectNodes('.//text()') | ForEach-Object { $_.Value }) -join ' ') -replace '\s+', ' '
                        if ($text.Length -gt 600) { $text.Substring(0, 600) } else { $text }
                    }
                    $cluster = $x.SelectSingleNode("//*[local-name()='ClusterResult']")
                    $results = @(foreach ($r in $x.SelectNodes("//*[local-name()='NodeResult']")) {
                        $installs = @($r.SelectNodes("*[local-name()='InstallResults']/*[local-name()='UpdateInstallResult']"))
                        $name = ''; if ($installs) { $name = Value $installs[0] 'NodeName' }
                        if (-not $name) { $n = $r.SelectSingleNode("*[local-name()='Node']"); if ($n) { $name = Value $n 'NodeName' } }
                        [pscustomobject]@{ node = $name; status = (Value $r 'Status'); failed = (Value $r 'NumberOfFailedUpdates'); after = (Value $r 'OSBuildAfterUpdate'); error = (Value $r 'ErrorRecordData')
                            codes = (@($installs | ForEach-Object { "$(Value $_ 'UpdateResultCode') ($(Value $_ 'ErrorCode'))" }) -join ', ') }
                    })
                    $at = ''; if ($file.BaseName -match '(\d{14})$') { $at = [datetime]::ParseExact($Matches[1], 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture).ToString('s') + 'Z' }
                    $report = [pscustomobject]@{ file = $file.Name; atUtc = $at; error = $(if ($cluster) { Value $cluster 'ErrorRecordData' } else { '' }); nodes = $results }
                }
            } catch { $reportError = $_.Exception.Message }
            [pscustomobject]@{
                build = "$($v.CurrentBuild).$($v.UBR)"; bootUtc = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().ToString('s') + 'Z'
                rebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
                clusterService = "$((Get-Service ClusSvc -ErrorAction SilentlyContinue).Status)"; report = $report; reportError = $reportError
            }
        }
        $clusterProbe = {
            $errors = @()
            function Try-Get($label, $block) { try { @(& $block) } catch { $script:errors += "${label}: $($_.Exception.Message)"; @() } }
            $nodes = Try-Get 'ノード' { Get-ClusterNode -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ name = "$($_.Name)"; state = "$($_.State)"; drain = "$($_.DrainStatus)" } } }
            $storage = Try-Get '記憶域' { Get-StorageFaultDomain -Type StorageScaleUnit -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ name = "$($_.FriendlyName)"; op = "$($_.OperationalStatus -join ',')" } } }
            $jobs = Try-Get '記憶域ジョブ' { Get-StorageJob -ErrorAction Stop | Where-Object { "$($_.JobState)" -ne 'Completed' } | ForEach-Object { "$($_.Name) $($_.JobState) $([int]$_.PercentComplete)%" } }
            $disks = Try-Get '仮想ディスク' { Get-VirtualDisk -ErrorAction Stop | Where-Object { "$($_.HealthStatus)" -ne 'Healthy' } | ForEach-Object { "$($_.FriendlyName) $($_.HealthStatus)" } }
            $cau = 'unknown'; try { $run = Get-CauRun -ClusterName (Get-Cluster).Name -ErrorAction Stop; $cau = if ("$run" -match 'RunNotInProgress') { 'idle' } else { 'running' } } catch { $errors += "CAU: $($_.Exception.Message)" }
            [pscustomobject]@{ nodes = $nodes; storage = $storage; jobs = $jobs; disks = $disks; cau = $cau; errors = $errors }
        }
        $machines = @(); $cluster = $null
        foreach ($node in $Nodes) {
            $session = $null
            try {
                $session = Open-Node $node
                $m = Invoke-Command -Session $session -ScriptBlock $recoverProbe | Select-Object build, bootUtc, rebootPending, clusterService, report, reportError
                $m | Add-Member -NotePropertyName name -NotePropertyValue (($node -split '\.')[0])
                $m | Add-Member -NotePropertyName error -NotePropertyValue ''
                $machines += $m
                if (-not $cluster) { $cluster = Invoke-Command -Session $session -ScriptBlock $clusterProbe | Select-Object nodes, storage, jobs, disks, cau, errors }
            } catch { $machines += [pscustomobject]@{ name = ($node -split '\.')[0]; error = $_.Exception.Message } }
            finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
        }
        if (-not $cluster) { throw (@($machines | ForEach-Object { "$($_.name): $($_.error)" }) -join ' / ') }
        return [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); machines = $machines; cluster = $cluster }
    }
    if ($Name -eq 'resumenode') {
        # Brings a paused node back. The conditions are checked again on the cluster right before.
        $target = "$($Arguments.node)"
        if ($target -notmatch '^[\w.-]+$') { throw 'ノード名が正しくありません' }
        $failback = [bool]($Arguments.failback -eq $true)
        $session = Open-AnyNode
        try {
            return (Invoke-Command -Session $session -ArgumentList $target, $failback -ScriptBlock {
                param($Node, $Failback)
                $ErrorActionPreference = 'Stop'
                if ("$(Get-CauRun -ClusterName (Get-Cluster).Name)" -notmatch 'RunNotInProgress') { throw '開始しません: CAU の実行中です' }
                $busy = @(Get-SolutionUpdate | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })
                if ($busy) { throw "開始しません: 更新が実行中です ($($busy[0].State))" }
                $state = "$((Get-ClusterNode -Name $Node).State)"
                if ($state -ne 'Paused') { throw "開始しません: $Node は一時停止中ではありません ($state)" }
                $unit = @(Get-StorageFaultDomain -Type StorageScaleUnit | Where-Object { "$($_.FriendlyName)" -eq $Node })
                $storage = ''
                if ($unit -and "$($unit[0].OperationalStatus)" -match 'Maintenance') { $unit[0] | Disable-StorageMaintenanceMode; $storage = '記憶域のメンテナンス モードを解除し、' }
                $mode = if ($Failback) { 'Immediate' } else { 'NoFailback' }
                Resume-ClusterNode -Name $Node -Failback $mode | Out-Null
                $roles = if ($Failback) { '移動していた役割を戻すよう指示しました。戻り終わるまで時間がかかります' } else { '役割は戻していません' }
                [pscustomobject]@{ node = $Node; detail = "${storage}ノードの一時停止を解除しました（今の状態: $((Get-ClusterNode -Name $Node).State)）。$roles" }
            } | Select-Object node, detail)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
    }
    if ($Name -eq 'update') {
        # Uses only the official cmdlets, after re-reading the live state on the node.
        $session = Open-AnyNode
        try {
            return (Invoke-Command -Session $session -ArgumentList $Arguments.action, $Arguments.resourceId, $Arguments.version, $Arguments.ignoreWarnings -ScriptBlock {
                param($Action, $Id, $Version, $IgnoreWarnings)
                $ErrorActionPreference = 'Stop'
                $active = 'InProgress|Installing|Preparing$|Downloading|HealthChecking'
                # The update service takes one request per client at a time; wait while another one is being served.
                function Invoke-Service($Block) {
                    for ($try = 1; ; $try++) {
                        try { return (& $Block) }
                        catch { if ($try -ge 36 -or "$($_.Exception.Message)" -notmatch 'already in progress') { throw }; Start-Sleep -Seconds 5 }
                    }
                }
                $environment = Invoke-Service { Get-SolutionUpdateEnvironment }
                if ("$($environment.State) $($environment.HealthState)" -match 'PreparationInProgress|UpdateInProgress|InProgress') { throw "開始しません: 環境で処理が実行中です ($($environment.State) / $($environment.HealthState))" }
                $all = @(Invoke-Service { Get-SolutionUpdate })
                # exact states: "NotApplicableBecauseAnotherUpdateIsInProgress" is not a running update
                $busy = @($all | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })
                if ($busy) { throw "開始しません: 別の更新が実行中です ($($busy[0].DisplayName): $($busy[0].State))" }
                $update = @($all | Where-Object { "$($_.ResourceId)" -eq $Id })
                if ($update.Count -ne 1) { throw '開始しません: 対象の更新が見つかりません' }
                if ("$($update[0].Version)" -ne $Version) { throw '開始しません: 確認入力したバージョンが一致しません' }
                $state = "$($update[0].State)"
                if ($Action -eq 'install' -and $state -notmatch '^(ReadyToInstall|HealthCheckFailed)$') { throw "開始しません: インストールは ReadyToInstall が必要です (現在 $state)" }
                if ($Action -eq 'install' -and $state -eq 'HealthCheckFailed' -and -not $IgnoreWarnings) { throw '開始しません: ヘルスチェックに失敗しています。重大な失敗は解消が必要です' }
                if ($Action -eq 'resume' -and $state -ne 'InstallationFailed') { throw "開始しません: 再実行はインストールに失敗した更新が対象です (現在 $state)" }
                if ($Action -eq 'prepare' -and $state -notmatch '^(Ready|ReadyToInstall|HealthCheckFailed|HealthCheckExpired|PreparationFailed|DownloadFailed)$') { throw "開始しません: この状態では準備できません ($state)" }
                if ($IgnoreWarnings -and @($update[0].HealthCheckResult | Where-Object { "$($_.Status)" -ne 'SUCCESS' -and "$($_.Severity)" -eq 'CRITICAL' })) { throw '開始しません: 重大な失敗があるため、警告の無視では進めません' }
                $options = @{}
                if ($Action -eq 'prepare') { $options.PrepareOnly = $true }
                if ($IgnoreWarnings) { $options.IgnoreWarnings = $true }
                for ($try = 1; ; $try++) {
                    try { $run = $update[0] | Start-SolutionUpdate @options; break }
                    catch {
                        if ($try -ge 36 -or "$($_.Exception.Message)" -notmatch 'already in progress') { throw }
                        Start-Sleep -Seconds 5
                        # never start twice: if the earlier request did get through, stop here
                        $now = @(Invoke-Service { Get-SolutionUpdate } | Where-Object { "$($_.ResourceId)" -eq $Id })
                        if ($Action -ne 'prepare' -and "$($now.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$') { $run = 'started'; break }
                        if ($Action -eq 'prepare' -and "$($now.State)" -match '^(Preparing|Downloading|HealthChecking)$') { $run = 'started'; break }
                    }
                }
                [pscustomobject]@{ action = $Action; version = $Version; run = "$run" }
            } | Select-Object action, version, run)
        } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
    }
    throw "Unknown task: $Name"
}

$tasks = @{}
foreach ($name in 'recheck', 'live', 'update', 'progress', 'override', 'datawrite', 'run', 'recover', 'resumenode') { $tasks[$name] = @{ job = $null; handle = $null; args = $null; started = $null; completed = $null; result = $null; error = $null } }
$rechecks = @{}
$recordsPath = Join-Path $PSScriptRoot 'admin-records.json'
$records = @()
if (Test-Path -LiteralPath $recordsPath) { try { $loaded = Get-Content -LiteralPath $recordsPath -Raw -Encoding UTF8 | ConvertFrom-Json; $records = @($loaded | ForEach-Object { $_ }) } catch { Write-Log "Records could not be read: $($_.Exception.Message)" } }

function Add-Record($Record) {
    $script:records = @($script:records) + $Record | Select-Object -Last 500
    try { Set-Content -LiteralPath $recordsPath -Value (ConvertTo-Json -InputObject @($script:records) -Depth 5) -Encoding UTF8 } catch { Write-Log "Records not saved: $($_.Exception.Message)" }
}

# Turns a warning-level re-check result into OK, only after the administrator confirmed it.
function Approve-Warning($Body) {
    $entry = $rechecks["$($Body.id)"]
    if (-not $Body.confirmed -or -not $entry -or -not $entry.warn) { return $false }
    $entry.ok = $true; $entry.warn = $false; $entry.accepted = $true
    Add-Record ([pscustomobject]@{ type = 'ack'; atUtc = [datetime]::UtcNow.ToString('o'); id = $entry.id; what = $entry.what; ok = $true; detail = '容量のひっ迫（80% 以下）を理解して OK に変更' })
    return $true
}

function Start-Task($Name, $Arguments) {
    $task = $tasks[$Name]
    if (-not $task -or $task.job -or $conn.needPassword) { return $false }
    # do not compete with our own start request for the update service
    if ($Name -in 'run', 'progress' -and $tasks.update.job) { return $false }
    if ($Name -in 'update', 'override', 'datawrite' -and ($pre.job -or $tasks.update.job -or $tasks.override.job -or $tasks.datawrite.job)) { return $false }
    if ($Name -eq 'resumenode' -and ($pre.job -or $tasks.update.job -or $tasks.override.job -or $tasks.datawrite.job)) { return $false }
    if ($Name -eq 'datawrite') {
        # the browser only names the records; their content comes from the server's own snapshot
        if (-not $Arguments.confirmed) { throw '警告の確認が必要です' }
        if (-not $state.json) { throw 'チェック結果を取得してから実行してください' }
        $snapshot = $state.json | ConvertFrom-Json
        $selections = @(foreach ($wanted in @($Arguments.items)) {
            $found = @($snapshot.checkFiles.results | Where-Object { "$($_.fileHash)" -eq "$($wanted.fileHash)" -and "$($_.fileName)" -ceq "$($wanted.fileName)" -and "$($_.itemIndex)" -eq "$($wanted.itemIndex)" })
            if ($found.Count -ne 1) { throw '対象の記録を特定できません。情報を読み直してください' }
            [pscustomobject]@{ scope = "$($snapshot.checkFiles.scope)"; fileName = "$($found[0].fileName)"; fileHash = "$($found[0].fileHash)"; itemIndex = $found[0].itemIndex; title = "$($found[0].title)"; target = "$($found[0].target)" }
        })
        if (-not $selections) { throw '書き換える記録を選んでください' }
        $Arguments = [pscustomobject]@{ what = "$($Arguments.what)"; selections = $selections; note = "$($Arguments.note)".Trim(); restartService = [bool]$Arguments.restartService }
    }
    if ($Name -eq 'override') {
        # the server decides what qualifies, from its own re-check results (not from the browser)
        $list = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'rules.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $Arguments | Add-Member -Force -NotePropertyName rules -NotePropertyValue @($list | ForEach-Object { $_ } | ForEach-Object {
            $done = $rechecks["$($_.what)"]
            [pscustomobject]@{ match = "$($_.match)"; ok = [bool]($done -and $done.ok); atUtc = "$($done.atUtc)"; urls = @($done.urls) }
        })
    }
    if ($Name -eq 'run') { $Arguments = [pscustomobject]@{ version = "$((Get-StartedUpdate).what)" } }
    $task.args = $Arguments; $task.started = [datetime]::UtcNow; $task.completed = $null; $task.error = $null
    if ($Name -notin 'live', 'progress', 'run') { $task.result = $null }
    $task.job = [powershell]::Create().AddScript($taskWorker.ToString()).AddArgument($Name).AddArgument($Arguments).AddArgument($Nodes).AddArgument($Credential).AddArgument($TestTasks).AddArgument($progressScript.ToString()).AddArgument($overrideScript.ToString()).AddArgument($dataUpdateScript.ToString()).AddArgument($moreProbeScript.ToString())
    $task.handle = $task.job.BeginInvoke()
    if ($Name -notin 'live', 'progress', 'run') { Write-Log "Task $Name started." }
    return $true
}

function Complete-Tasks {
    foreach ($name in @($tasks.Keys)) {
        $task = $tasks[$name]
        if (-not $task.job -or -not $task.handle.IsCompleted) { continue }
        try {
            $output = @($task.job.EndInvoke($task.handle))
            if ($output.Count -eq 0) { throw 'No result.' }
            $task.result = $output[0]
            if ($name -eq 'run') { try { ConvertTo-Json -InputObject $task.result -Depth 6 -Compress | Set-Content -LiteralPath $runPath -Encoding UTF8 } catch { Write-Log "Run cache not saved: $($_.Exception.Message)" } }            if ($name -eq 'recheck') {
                $rows = @($task.result.rows)
                $ok = $task.result.complete -and $rows.Count -gt 0 -and -not @($rows | Where-Object { -not $_.ok })
                $unknown = -not $ok -and @($rows | Where-Object { $_.unknown }).Count -gt 0 -and -not @($rows | Where-Object { -not $_.ok -and -not $_.unknown })
                $warn = -not $ok -and $task.result.complete -and @($rows | Where-Object { $_.warn }).Count -gt 0 -and -not @($rows | Where-Object { -not $_.ok -and -not $_.warn })
                $entry = [pscustomobject]@{ warn = [bool]$warn; accepted = $false; id = "$($task.args.id)"; what = "$($task.args.what)"; atUtc = [datetime]::UtcNow.ToString('o'); ok = [bool]$ok; unknown = [bool]$unknown; complete = $task.result.complete; rows = $rows; urls = @($task.args.urls) }
                $rechecks[$entry.id] = $entry
                Add-Record ([pscustomobject]@{ type = 'recheck'; atUtc = $entry.atUtc; id = $entry.id; what = $entry.what; ok = $entry.ok; detail = (@($rows | Where-Object { -not $_.ok } | ForEach-Object { "$($_.node): $($_.detail)" }) -join ' | ') })
            }
            if ($name -eq 'override') { Add-Record ([pscustomobject]@{ type = 'override'; atUtc = [datetime]::UtcNow.ToString('o'); id = "$($task.args.action)"; what = "$($task.args.version)"; ok = $true; detail = "$($task.result.count) 件 / 前: $($task.result.before) / 後: $($task.result.after)" }) }
            if ($name -eq 'datawrite') { Add-Record ([pscustomobject]@{ type = 'override'; atUtc = [datetime]::UtcNow.ToString('o'); id = 'data'; what = "$($task.args.what)"; keys = @($task.args.selections | ForEach-Object { "$($_.scope)|$($_.fileName)|$($_.itemIndex)" }); ok = $true; detail = "$($task.result.count) 件を書き換え。メモ: $($task.args.note) $($task.result.restartError)" }) }
            if ($name -eq 'resumenode') { Add-Record ([pscustomobject]@{ type = 'recover'; atUtc = [datetime]::UtcNow.ToString('o'); id = 'resumenode'; what = "$($task.args.node)"; ok = $true; detail = "$($task.result.detail)" }) }
            if ($name -eq 'update') { Add-Record ([pscustomobject]@{ type = 'update'; atUtc = [datetime]::UtcNow.ToString('o'); id = "$($task.args.action)"; what = "$($task.args.version)"; ok = $true; detail = "$($task.result.run)" }) }
        } catch {
            $task.error = $_.Exception.GetBaseException().Message
            Write-Log "Task $name failed: $($task.error)"
            if ($name -eq 'override') { Add-Record ([pscustomobject]@{ type = 'override'; atUtc = [datetime]::UtcNow.ToString('o'); id = "$($task.args.action)"; what = "$($task.args.version)"; ok = $false; detail = $task.error }) }
            if ($name -eq 'datawrite') { Add-Record ([pscustomobject]@{ type = 'override'; atUtc = [datetime]::UtcNow.ToString('o'); id = 'data'; what = "$($task.args.what)"; ok = $false; detail = $task.error }) }
            if ($name -eq 'resumenode') { Add-Record ([pscustomobject]@{ type = 'recover'; atUtc = [datetime]::UtcNow.ToString('o'); id = 'resumenode'; what = "$($task.args.node)"; ok = $false; detail = $task.error }) }
            if ($name -eq 'update') { Add-Record ([pscustomobject]@{ type = 'update'; atUtc = [datetime]::UtcNow.ToString('o'); id = "$($task.args.action)"; what = "$($task.args.version)"; ok = $false; detail = $task.error }) }
        } finally {
            $task.completed = [datetime]::UtcNow
            $task.job.Dispose(); $task.job = $null
            if ($name -eq 'update' -and -not $task.error) { [void](Start-Task 'run' $null); [void](Start-Task 'live' $null) }
            if ($name -eq 'resumenode') { [void](Start-Task 'recover' $null); [void](Start-Task 'live' $null) }
            if ($name -in 'override', 'datawrite' -or ($name -eq 'update' -and -not $task.error)) { Start-Collection }
        }
    }
}

$runPath = Join-Path $PSScriptRoot 'last-run.json'
if (Test-Path -LiteralPath $runPath) { try { $tasks.run.result = Get-Content -LiteralPath $runPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Write-Log "Run cache not read: $($_.Exception.Message)" } }

function Get-StartedUpdate { @($script:records | Where-Object { $_.type -eq 'update' -and $_.ok }) | Select-Object -Last 1 }

# Keeps the progress of a running update fresh, even while no browser is open.
function Update-RunProgress {
    $task = $tasks.run
    if (-not @($Nodes).Count) { return }
    if ($task.job -or ($task.completed -and ([datetime]::UtcNow - $task.completed).TotalSeconds -lt 15)) { return }
    $started = Get-StartedUpdate
    $recent = $started -and ([datetime]::UtcNow - ([datetimeoffset]"$($started.atUtc)").UtcDateTime).TotalMinutes -lt 15
    $active = @($task.result.updates | Where-Object { "$($_.state)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })
    if (-not $task.completed -or $recent -or $active) { [void](Start-Task 'run' $null) }
}

function Get-TaskState($Name) {
    $task = $tasks[$Name]
    [ordered]@{
        running = [bool]$task.job
        startedUtc = if ($task.started) { $task.started.ToString('o') } else { $null }
        completedUtc = if ($task.completed) { $task.completed.ToString('o') } else { $null }
        result = $task.result
        error = $task.error
        args = $task.args
    }
}
