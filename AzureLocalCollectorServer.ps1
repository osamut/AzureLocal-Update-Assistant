[CmdletBinding()]
param(
    [string[]] $Nodes = @(),
    [System.Management.Automation.PSCredential] $Credential,
    [int] $Port = 44592,
    [int] $RefreshSeconds = 300,
    [switch] $NoBrowser,
    [string] $TestCollector,
    [string] $TestPrecheck,
    [string] $TestTasks,
    [string] $TestConnect,
    [string] $TestArm
)

$ErrorActionPreference = 'Stop'
$htmlPath = Join-Path $PSScriptRoot 'index.html'
$collectorPath = Join-Path $PSScriptRoot 'Collect-AzureLocalSnapshot.ps1'
$logPath = Join-Path $PSScriptRoot 'server.log'
$errorPath = Join-Path $PSScriptRoot 'last-errors.txt'
foreach ($required in @($htmlPath, $collectorPath)) {
    if (-not (Test-Path -LiteralPath $required)) { throw "Required file not found: $required" }
}
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Log([string] $Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8 } catch {}
}

# Runs in a background runspace so the web page stays responsive while nodes are queried.
$worker = {
    param($Nodes, $Credential, $CollectorText, $Validators, $TestCollector)
    $ErrorActionPreference = 'Stop'
    if ($TestCollector) { return (& $TestCollector) }
    $connectionErrors = @()
    foreach ($node in $Nodes) {
        $session = $null
        try {
            $open = @{ ComputerName = $node }
            if ($Credential) { $open.Credential = $Credential }
            $session = New-PSSession @open
            $json = Invoke-Command -Session $session -ArgumentList $CollectorText, ([bool]$Validators) -ScriptBlock {
                param($Text, $SkipValidators)
                $id = [guid]::NewGuid().ToString('N')
                $script = Join-Path $env:TEMP "AzureLocal-Collector-$id.ps1"
                $output = Join-Path $env:TEMP "AzureLocal-Snapshot-$id.json"
                try {
                    [IO.File]::WriteAllText($script, $Text, (New-Object Text.UTF8Encoding($true)))
                    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue
                    & $script -OutputPath $output -SkipValidators:$SkipValidators | Out-Null
                    [IO.File]::ReadAllText($output)
                } finally {
                    Remove-Item -LiteralPath $script, $output -Force -ErrorAction SilentlyContinue
                }
            }
            # Cluster-wide data is identical on every node, so one successful node is enough.
            $snapshot = ($json -join "`n") | ConvertFrom-Json
            if ($Validators) { $snapshot.validators = @($Validators) }
            # Re-test endpoints that the official check reported as failed, from every node. Read-only; official results are not changed.
            $failed = @(@($snapshot.environment.healthCheckResult) + @($snapshot.updates | Where-Object { "$($_.state)" -eq 'ReadyToInstall' } | ForEach-Object { $_.healthCheckResult }) |
                Where-Object { $_ -and "$($_.Status)" -match 'FAIL' -and "$($_.TargetResourceName)" -match '^https?://' } |
                ForEach-Object { "$($_.TargetResourceName)" } | Sort-Object -Unique)
            $verification = @()
            if ($failed.Count -gt 0) {
                foreach ($target in $Nodes) {
                    $check = $null
                    try {
                        $o = @{ ComputerName = $target }
                        if ($Credential) { $o.Credential = $Credential }
                        $check = New-PSSession @o
                        $verification += @(Invoke-Command -Session $check -ArgumentList (,@($failed | Select-Object -First 20)) -ScriptBlock {
                            param($Urls)
                            $ProgressPreference = 'SilentlyContinue'
                            foreach ($url in $Urls) {
                                $ok = 0; $last = $null
                                foreach ($i in 1..3) {
                                    try { Invoke-WebRequest $url -UseBasicParsing -TimeoutSec 20 | Out-Null; $ok++ }
                                    catch { if ($_.Exception.Response) { $ok++ } else { $last = $_.Exception.Message } }
                                }
                                [pscustomobject]@{ url = $url; node = $env:COMPUTERNAME; reached = $ok; attempts = 3; error = $last; testedUtc = [datetime]::UtcNow.ToString('o') }
                            }
                        } | Select-Object url, node, reached, attempts, error, testedUtc)
                    } catch {
                        $connectionErrors += [pscustomobject]@{ section = 'verification'; message = "${target}: $($_.Exception.Message)" }
                    } finally {
                        if ($check) { Remove-PSSession $check -ErrorAction SilentlyContinue }
                    }
                }
            }
            $snapshot | Add-Member -NotePropertyName verification -NotePropertyValue @($verification) -Force
            $snapshot.errors = @(@($snapshot.errors) + $connectionErrors | Where-Object { $_ })
            return $snapshot
        } catch {
            $connectionErrors += [pscustomobject]@{ section = 'nodeConnection'; message = "${node}: $($_.Exception.Message)" }
        } finally {
            if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue }
        }
    }
    throw (($connectionErrors | ForEach-Object { $_.message }) -join ' / ')
}

$state = @{ json = $null; started = $null; completed = $null; lastError = $null; validators = $null; job = $null; handle = $null }

# Show the previous result immediately after a restart, while the new collection runs.
$cachePath = Join-Path $PSScriptRoot 'last-snapshot.json'
if (Test-Path -LiteralPath $cachePath) {
    try { $state.json = [IO.File]::ReadAllText($cachePath); $state.completed = (Get-Item -LiteralPath $cachePath).LastWriteTimeUtc } catch { Write-Log "Snapshot cache not read: $($_.Exception.Message)" }
}

function Start-Collection {
    if ($state.job -or $tasks.update.job -or $conn.needPassword -or -not @($Nodes).Count) { return }
    $state.started = [datetime]::UtcNow
    $text = [IO.File]::ReadAllText($collectorPath)
    $state.job = [powershell]::Create().AddScript($worker.ToString()).AddArgument($Nodes).AddArgument($Credential).AddArgument($text).AddArgument($state.validators).AddArgument($TestCollector)
    $state.handle = $state.job.BeginInvoke()
    Write-Log 'Collection started.'
}

function Restore-Unread($Snapshot, $PreviousJson) {
    $failed = @($Snapshot.errors | ForEach-Object { "$($_.section)" })
    if (-not $PreviousJson -or -not @($failed | Where-Object { $_ -in 'updates', 'environment' })) { return }
    $previous = $PreviousJson | ConvertFrom-Json
    if ($failed -contains 'updates' -and @($previous.updates).Count) {
        $Snapshot | Add-Member -NotePropertyName updates -NotePropertyValue @($previous.updates) -Force
        $Snapshot | Add-Member -NotePropertyName updatesStale -NotePropertyValue $true -Force
    }
    if ($failed -contains 'environment' -and $previous.environment) { $Snapshot | Add-Member -NotePropertyName environment -NotePropertyValue $previous.environment -Force }
}

function Complete-Collection {
    if (-not $state.job -or -not $state.handle.IsCompleted) { return }
    try {
        $result = @($state.job.EndInvoke($state.handle))
        if ($result.Count -eq 0) { throw 'Collector returned no data.' }
        $snapshot = $result[0]
        if (@($snapshot.validators).Count -gt 0) { $state.validators = @($snapshot.validators) }
        Restore-Unread $snapshot $state.json
        $merged = @(Add-History $snapshot.failureHistory)
        $snapshot | Add-Member -NotePropertyName failureHistory -NotePropertyValue $merged -Force
        $state.json = ConvertTo-Json -InputObject $snapshot -Depth 20 -Compress
        $state.lastError = $null
        try { [IO.File]::WriteAllText($cachePath, $state.json, $utf8) } catch { Write-Log "Snapshot cache not saved: $($_.Exception.Message)" }
        $list = @($snapshot.errors | ForEach-Object { '[{0}] {1}' -f $_.section, $_.message })
        Set-Content -LiteralPath $errorPath -Value $list -Encoding UTF8
        Write-Log ('Collection completed in {0:N0}s with {1} error(s). See last-errors.txt.' -f ([datetime]::UtcNow - $state.started).TotalSeconds, $list.Count)
    } catch {
        $state.lastError = $_.Exception.Message
        Write-Log "Collection failed: $($state.lastError)"
    } finally {
        $state.completed = [datetime]::UtcNow
        $state.job.Dispose()
        $state.job = $null
    }
}

# Runs the system health check once, only when nothing else is running, then waits for a newer result.
$precheckWorker = {
    param($Nodes, $Credential, $TestPrecheck)
    $ErrorActionPreference = 'Stop'
    if ($TestPrecheck) { return (& $TestPrecheck) }
    $session = $null
    foreach ($node in $Nodes) {
        $open = @{ ComputerName = $node }
        if ($Credential) { $open.Credential = $Credential }
        try { $session = New-PSSession @open; break } catch { $connectError = $_.Exception.Message }
    }
    if (-not $session) { throw "Cannot connect to any node: $connectError" }
    try {
        Invoke-Command -Session $session -ScriptBlock {
            $ErrorActionPreference = 'Stop'
            $active = 'InProgress|Installing|Preparing|Downloading|HealthChecking'
            $before = Get-SolutionUpdateEnvironment
            if ("$($before.State) $($before.HealthState)" -match $active) { throw "Not started: environment is busy ($($before.State) / $($before.HealthState))." }
            $busy = @(Get-SolutionUpdate | Where-Object { "$($_.State)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })
            if ($busy) { throw "Not started: an update operation is running ($($busy[0].DisplayName): $($busy[0].State))." }
            Invoke-SolutionUpdatePrecheck -SystemHealth | Out-Null
            $deadline = (Get-Date).AddMinutes(60)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 30
                try { $now = Get-SolutionUpdateEnvironment } catch { continue }
                if ($now.HealthCheckDate -gt $before.HealthCheckDate -and "$($now.HealthState)" -ne 'InProgress') {
                    return "HealthState $($before.HealthState) -> $($now.HealthState)"
                }
            }
            throw 'Started, but completion was not confirmed within 60 minutes. Do not rerun before checking the node.'
        }
    } finally { Remove-PSSession $session -ErrorAction SilentlyContinue }
}

$pre = @{ job = $null; handle = $null; started = $null; completed = $null; result = $null; error = $null }

function Start-Precheck {
    if ($pre.job -or $tasks.override.job -or $tasks.datawrite.job -or $conn.needPassword) { return $false }
    $pre.started = [datetime]::UtcNow; $pre.completed = $null; $pre.result = $null; $pre.error = $null
    $pre.job = [powershell]::Create().AddScript($precheckWorker.ToString()).AddArgument($Nodes).AddArgument($Credential).AddArgument($TestPrecheck)
    $pre.handle = $pre.job.BeginInvoke()
    Write-Log 'System health precheck requested.'
    return $true
}

function Complete-Precheck {
    if (-not $pre.job -or -not $pre.handle.IsCompleted) { return }
    try {
        $pre.result = [string](@($pre.job.EndInvoke($pre.handle))[0])
        Write-Log "Precheck finished: $($pre.result)"
    } catch {
        $pre.error = $_.Exception.GetBaseException().Message
        Write-Log "Precheck failed: $($pre.error)"
    } finally {
        $pre.completed = [datetime]::UtcNow
        $pre.job.Dispose(); $pre.job = $null
        Start-Collection
    }
}

$historyPath = Join-Path $PSScriptRoot 'history.json'
$history = @{}
if (Test-Path -LiteralPath $historyPath) {
    try { $loaded = Get-Content -LiteralPath $historyPath -Raw -Encoding UTF8 | ConvertFrom-Json; foreach ($h in $loaded) { if ($h.atUtc) { $history["$($h.title)|$($h.target)|$($h.node)|$($h.atUtc)"] = $h } } }
    catch { Write-Log "History file could not be read: $($_.Exception.Message)" }
}

function Add-History($Items) {
    foreach ($h in @($Items)) { if ($h -and $h.atUtc) { $history["$($h.title)|$($h.target)|$($h.node)|$($h.atUtc)"] = $h } }
    $limit = [datetime]::UtcNow.AddDays(-90).ToString('s')
    foreach ($key in @($history.Keys)) { if ("$($history[$key].atUtc)" -lt $limit) { $history.Remove($key) } }
    $list = @($history.Values | Sort-Object { $_.atUtc })
    try { Set-Content -LiteralPath $historyPath -Value (ConvertTo-Json -InputObject $list -Depth 4 -Compress) -Encoding UTF8 } catch { Write-Log "History not saved: $($_.Exception.Message)" }
    return $list
}

. (Join-Path $PSScriptRoot 'AzureLocalTasks.ps1')
$TestArmScript = $TestArm
. (Join-Path $PSScriptRoot 'AzureLocalExtensions.ps1')
. (Join-Path $PSScriptRoot 'AzureLocalConnection.ps1')

function Send-Response($Context, [int] $Status, [string] $Type, [byte[]] $Bytes) {
    $Context.Response.StatusCode = $Status
    $Context.Response.ContentType = $Type
    $Context.Response.Headers['Cache-Control'] = 'no-store'
    $Context.Response.ContentLength64 = $Bytes.Length
    $Context.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
}

function Get-StatusJson {
    ConvertTo-Json -Compress -Depth 9 -InputObject ([ordered]@{
        collecting = [bool]$state.job
        connection = (Get-ConnectionState)
        azure = (Get-AzureState)
        startedUtc = if ($state.started) { $state.started.ToString('o') } else { $null }
        completedUtc = if ($state.completed) { $state.completed.ToString('o') } else { $null }
        hasSnapshot = [bool]$state.json
        lastError = $state.lastError
        refreshSeconds = $RefreshSeconds
        tasks = [ordered]@{ recheck = (Get-TaskState 'recheck'); update = (Get-TaskState 'update'); live = (Get-TaskState 'live'); progress = (Get-TaskState 'progress'); override = (Get-TaskState 'override'); datawrite = (Get-TaskState 'datawrite'); run = (Get-TaskState 'run'); recover = (Get-TaskState 'recover'); resumenode = (Get-TaskState 'resumenode') }
        rechecks = @($rechecks.Values)
        records = @($records)
        precheck = [ordered]@{
            running = [bool]$pre.job
            startedUtc = if ($pre.started) { $pre.started.ToString('o') } else { $null }
            completedUtc = if ($pre.completed) { $pre.completed.ToString('o') } else { $null }
            result = $pre.result
            error = $pre.error
        }
    })
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
# the Azure sign-in page returns to http://localhost
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Start()
Write-Log "Listening on http://127.0.0.1:$Port/ . Keep this window open. Press Ctrl+C to stop."

try {
    Start-Collection
    if (-not $NoBrowser) { Start-Process "http://127.0.0.1:$Port/" }
    $pending = $listener.GetContextAsync()
    while ($listener.IsListening) {
        try {
            Complete-Collection
            Complete-Precheck
            Complete-Tasks
            Update-RunProgress
            Complete-Connect
            Complete-Azure
            if (-not $state.job -and -not $conn.needPassword -and @($Nodes).Count -and ([datetime]::UtcNow - $state.completed).TotalSeconds -ge [Math]::Max(10, $RefreshSeconds)) { Start-Collection }
        } catch { Write-Log "Scheduler error: $($_.Exception.Message)" }

        if (-not $pending.Wait(500)) { continue }
        $context = $pending.Result
        $pending = $listener.GetContextAsync()
        try {
            switch ($context.Request.Url.AbsolutePath) {
                '/' {
                    $query = $context.Request.QueryString
                    if ($query['state'] -and ($query['code'] -or $query['error'])) {
                        Complete-AzureLogin $query
                        $context.Response.Redirect("http://127.0.0.1:$Port/#settings")
                    } else { Send-Response $context 200 'text/html; charset=utf-8' ([IO.File]::ReadAllBytes($htmlPath)) }
                }
                '/api/azure' {
                    if ($context.Request.HttpMethod -eq 'POST' -and $context.Request.Headers['X-Assistant'] -eq '1' -and $context.Request.ContentLength64 -lt 16384) {
                        $reader = New-Object IO.StreamReader($context.Request.InputStream, $utf8)
                        $body = $reader.ReadToEnd() | ConvertFrom-Json
                        $reader.Dispose()
                        $code = if (Start-AzureRequest $body) { 202 } else { 409 }
                        Send-Response $context $code 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson)))
                    } else { $context.Response.StatusCode = 405 }
                }
                '/api/status' { Send-Response $context 200 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson))) }
                '/api/snapshot' {
                    if ($state.json) { Send-Response $context 200 'application/json; charset=utf-8' ($utf8.GetBytes($state.json)) }
                    else { Send-Response $context 503 'text/plain; charset=utf-8' ($utf8.GetBytes('No snapshot yet.')) }
                }
                '/api/collect' {
                    if ($context.Request.HttpMethod -eq 'POST' -and $context.Request.Headers['X-Assistant'] -eq '1') {
                        Start-Collection
                        Send-Response $context 202 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson)))
                    } else { $context.Response.StatusCode = 405 }
                }
                '/api/precheck' {
                    if ($context.Request.HttpMethod -eq 'POST' -and $context.Request.Headers['X-Assistant'] -eq '1') {
                        $code = if (Start-Precheck) { 202 } else { 409 }
                        Send-Response $context $code 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson)))
                    } else { $context.Response.StatusCode = 405 }
                }
                '/error-guide.json' { Send-Response $context 200 'application/json; charset=utf-8' ([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'error-guide.json'))) }
                '/rules.json' { Send-Response $context 200 'application/json; charset=utf-8' ([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'rules.json'))) }
                { $_ -in '/api/task', '/api/record' } {
                    if ($context.Request.HttpMethod -eq 'POST' -and $context.Request.Headers['X-Assistant'] -eq '1' -and $context.Request.ContentLength64 -lt 65536) {
                        $reader = New-Object IO.StreamReader($context.Request.InputStream, $utf8)
                        $body = $reader.ReadToEnd() | ConvertFrom-Json
                        $reader.Dispose()
                        $code = 202
                        if ($context.Request.Url.AbsolutePath -eq '/api/record') {
                            if (-not (Approve-Warning $body)) { $code = 409 }
                        } elseif (-not (Start-Task "$($body.task)" $body)) { $code = 409 }
                        Send-Response $context $code 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson)))
                    } else { $context.Response.StatusCode = 405 }
                }
                '/api/connection' {
                    if ($context.Request.HttpMethod -eq 'POST' -and $context.Request.Headers['X-Assistant'] -eq '1' -and $context.Request.ContentLength64 -lt 8192) {
                        $reader = New-Object IO.StreamReader($context.Request.InputStream, $utf8)
                        # parse errors would quote the body (and the password), so they are never logged
                        $body = $null; try { $body = $reader.ReadToEnd() | ConvertFrom-Json } catch {}
                        $reader.Dispose()
                        $code = if ($body -and (Start-Connect $body)) { 202 } else { 409 }
                        $body = $null
                        Send-Response $context $code 'application/json; charset=utf-8' ($utf8.GetBytes((Get-StatusJson)))
                    } else { $context.Response.StatusCode = 405 }
                }
                default { $context.Response.StatusCode = 404 }
            }
        } catch {
            if ($_.Exception.GetBaseException() -isnot [System.Net.HttpListenerException]) { Write-Log "Request error: $($_.Exception.Message)" }
            try { Send-Response $context 400 'application/json; charset=utf-8' ($utf8.GetBytes((ConvertTo-Json -Compress @{ error = $_.Exception.Message }))) } catch {} # the response was already sent or the browser is gone
        } finally {
            # A browser that already disconnected must not take the server down.
            try { $context.Response.Close() } catch { Write-Log "Response close ignored: $($_.Exception.Message)" }
        }
    }
} catch {
    Write-Log "Server stopped by error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
    throw
} finally {
    if ($state.job) { $state.job.Dispose() }
    if ($pre.job) { Write-Log 'A precheck was still running; check the node before running it again.' }
    $listener.Close()
    Write-Log 'Server stopped.'
}