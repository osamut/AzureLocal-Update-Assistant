# Connection settings: target cluster and administrator. The password lives only in this process.

$connectWorker = {
    param($Entered, $Credential, $TestConnect)
    $ErrorActionPreference = 'Stop'
    if ($TestConnect) { return (& $TestConnect $Entered $Credential) }
    $results = @(); $cluster = ''; $members = @(); $suffix = ''; $reached = 0
    function Test-Target($target) {
        $session = $null
        try {
            $open = @{ ComputerName = $target; SessionOption = (New-PSSessionOption -OpenTimeout 30000) }
            if ($Credential) { $open.Credential = $Credential }
            $session = New-PSSession @open
            $info = Invoke-Command -Session $session -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                if (-not (Get-Command Get-SolutionUpdate -ErrorAction SilentlyContinue)) { throw 'Azure Local の更新コマンドがありません' }
                [pscustomobject]@{ cluster = (Get-Cluster).Name; self = $env:COMPUTERNAME; nodes = @(Get-ClusterNode | ForEach-Object { "$($_.Name)" }) }
            }
            [pscustomobject]@{ ok = $true; info = $info; error = '' }
        } catch { [pscustomobject]@{ ok = $false; info = $null; error = $_.Exception.Message } }
        finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
    }
    # 1) The cluster name (or any node) tells us the cluster and all of its nodes.
    foreach ($name in $Entered) {
        $first = Test-Target $name
        if (-not $first.ok) { $results += [pscustomobject]@{ node = $name; ok = $false; detail = $first.error }; continue }
        $cluster = "$($first.info.cluster)"; $members = @($first.info.nodes)
        if ($name -match '^[^.\d][^.]*(\..+)$') { $suffix = $Matches[1] }
        $results += [pscustomobject]@{ node = $name; ok = $true; detail = "クラスター $cluster に接続できました（応答: $($first.info.self)）" }
        break
    }
    # 2) Check each node directly: the checks and the live view talk to nodes one by one.
    $nodes = @(foreach ($member in $members) { "$member$suffix" })
    foreach ($node in $nodes) {
        if (@($results | Where-Object { $_.node -eq $node })) { $reached++; continue }
        $check = Test-Target $node
        if ($check.ok -and "$($check.info.cluster)" -eq $cluster) { $reached++; $results += [pscustomobject]@{ node = $node; ok = $true; detail = 'ノードに接続できました' } }
        else { $results += [pscustomobject]@{ node = $node; ok = $false; detail = "このノードには今は接続できません（再起動中などでも、一覧には残します）。$($check.error)" } }
    }
    # a node that is down stays in the list; nothing is applied if no node answers directly
    if (-not $reached) { $nodes = @() }
    [pscustomobject]@{ cluster = $cluster; members = $members; nodes = $nodes; results = $results }
}
$connectionPath = Join-Path $PSScriptRoot 'connection.json'
$defaultNodes = @($Nodes)
$conn = @{ job = $null; handle = $null; pending = $null; results = $null; error = $null; revision = 0; needPassword = $false; cluster = ''; mode = 'current'; user = ''; saved = $false }
if ($Credential) { $conn.mode = 'user'; $conn.user = $Credential.UserName }

function Get-ShortNames($List) { (@($List | ForEach-Object { ("$_" -split '\.')[0].ToUpperInvariant() }) | Sort-Object) -join ',' }

# The first cluster keeps its files next to the tool; every other cluster gets its own folder.
function Set-DataRoot([string] $Cluster, $Members) {
    $dir = $PSScriptRoot
    $ownerPath = Join-Path $PSScriptRoot 'data-owner.txt'
    $owner = if (Test-Path -LiteralPath $ownerPath) { "$(Get-Content -LiteralPath $ownerPath -TotalCount 1)".Trim() } else { Get-ShortNames $defaultNodes }
    if (-not $owner -and $Cluster) { $owner = Get-ShortNames $Members }
    if ($owner -and -not (Test-Path -LiteralPath $ownerPath)) { Set-Content -LiteralPath $ownerPath -Value $owner -Encoding UTF8 }
    if ($Cluster -and (Get-ShortNames $Members) -ne $owner) {
        $dir = Join-Path (Join-Path $PSScriptRoot 'data') ($Cluster -replace '[^A-Za-z0-9_-]', '_')
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $script:historyPath = Join-Path $dir 'history.json'
    $script:recordsPath = Join-Path $dir 'admin-records.json'
    $script:cachePath = Join-Path $dir 'last-snapshot.json'
    $script:runPath = Join-Path $dir 'last-run.json'
    $script:errorPath = Join-Path $dir 'last-errors.txt'
    $script:azurePath = Join-Path $dir 'azure.json'
    $script:extensionBackup = Join-Path $dir 'extension-backup'
    Reset-Azure
    $script:history = @{}
    $script:records = @()
    $script:rechecks = @{}
    $state.json = $null; $state.completed = $null; $state.lastError = $null; $state.validators = $null
    try {
        if (Test-Path -LiteralPath $historyPath) { foreach ($h in (Get-Content -LiteralPath $historyPath -Raw -Encoding UTF8 | ConvertFrom-Json)) { if ($h.atUtc) { $script:history["$($h.title)|$($h.target)|$($h.node)|$($h.atUtc)"] = $h } } }
        if (Test-Path -LiteralPath $recordsPath) { $script:records = @(Get-Content -LiteralPath $recordsPath -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ }) }
        if (Test-Path -LiteralPath $cachePath) { $state.json = [IO.File]::ReadAllText($cachePath); $state.completed = (Get-Item -LiteralPath $cachePath).LastWriteTimeUtc }
        if (Test-Path -LiteralPath $runPath) { $tasks.run.result = Get-Content -LiteralPath $runPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    } catch { Write-Log "Stored data could not be read: $($_.Exception.Message)" }
}

if (Test-Path -LiteralPath $connectionPath) {
    try {
        $stored = Get-Content -LiteralPath $connectionPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $Nodes = [string[]]@($stored.nodes)
        $conn.cluster = "$($stored.cluster)"; $conn.saved = $true
        if ($stored.mode -eq 'user') {
            $conn.mode = 'user'; $conn.user = "$($stored.user)"
            if (-not $Credential -or $Credential.UserName -ne $conn.user) { $Credential = $null; $conn.needPassword = $true }
        } else { $conn.mode = 'current'; $conn.user = ''; $Credential = $null }
        Set-DataRoot $conn.cluster $stored.nodes
    } catch { Write-Log "Connection settings could not be read: $($_.Exception.Message)" }
}

function Get-ConnectionState {
    [ordered]@{
        nodes = @($Nodes); cluster = $conn.cluster; mode = $conn.mode; user = $conn.user; runAs = "$env:USERDOMAIN\$env:USERNAME"; computer = $env:COMPUTERNAME
        needPassword = $conn.needPassword; testing = [bool]$conn.job; results = $conn.results; error = $conn.error; revision = $conn.revision
    }
}

function Start-Connect($Body) {
    if ($conn.job) { return $false }
    $conn.error = $null; $conn.results = $null
    $entered = [string[]]@("$($Body.nodes)" -split '[,;\s]+' | Where-Object { $_ })
    $user = "$($Body.user)".Trim()
    if (-not $entered -or $entered.Count -gt 16 -or @($entered | Where-Object { $_ -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$' })) { $conn.error = 'クラスター名を確認してください（英数字、ハイフン、ピリオド）'; return $false }
    if ($tasks.update.job -or $tasks.override.job -or $tasks.datawrite.job -or $tasks.recheck.job -or $pre.job) { $conn.error = 'このツールの処理が実行中です。終わってから切り替えてください'; return $false }
    $credential = $null
    if ($Body.mode -eq 'user') {
        if (-not $user -or -not "$($Body.password)") { $conn.error = 'ユーザー名とパスワードを入力してください'; return $false }
        $secure = New-Object Security.SecureString
        foreach ($char in "$($Body.password)".ToCharArray()) { $secure.AppendChar($char) }
        $credential = New-Object Management.Automation.PSCredential($user, $secure)
    }
    $conn.pending = @{ credential = $credential; user = $(if ($credential) { $user } else { '' }); mode = $(if ($credential) { 'user' } else { 'current' }) }
    $conn.job = [powershell]::Create().AddScript($connectWorker.ToString()).AddArgument($entered).AddArgument($credential).AddArgument($TestConnect)
    $conn.handle = $conn.job.BeginInvoke()
    Write-Log "Connection test started for $($entered -join ', ')."
    return $true
}

function Complete-Connect {
    if (-not $conn.job -or -not $conn.handle.IsCompleted) { return }
    try {
        $result = @($conn.job.EndInvoke($conn.handle))[0]
        $conn.results = @($result.results)
        if (-not @($result.nodes).Count) { throw '接続できませんでした。今の接続先のままです。' }
        # drop work that still belongs to the previous target
        foreach ($name in @($tasks.Keys)) { $task = $tasks[$name]; if ($task.job) { [void]$task.job.BeginStop($null, $null); $task.job = $null }; $task.result = $null; $task.error = $null; $task.args = $null; $task.completed = $null }
        if ($state.job) { [void]$state.job.BeginStop($null, $null); $state.job = $null }
        $script:Nodes = [string[]]@($result.nodes)
        $script:Credential = $conn.pending.credential
        $conn.mode = $conn.pending.mode; $conn.user = $conn.pending.user; $conn.cluster = "$($result.cluster)"; $conn.needPassword = $false
        $pre.result = $null; $pre.error = $null; $pre.completed = $null
        Set-DataRoot $conn.cluster $result.nodes
        Set-Content -LiteralPath $connectionPath -Encoding UTF8 -Value (ConvertTo-Json -InputObject ([ordered]@{ nodes = @($result.nodes); cluster = $conn.cluster; mode = $conn.mode; user = $conn.user }))
        $conn.revision++
        Write-Log "Connected to cluster $($conn.cluster)."
        Start-Collection
    } catch {
        $conn.error = $_.Exception.GetBaseException().Message
        Write-Log 'Connection test failed.'
    } finally {
        $conn.pending = $null
        $conn.job.Dispose(); $conn.job = $null
    }
}
