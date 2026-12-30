$ErrorActionPreference = 'Stop'
$base = Split-Path $PSScriptRoot -Parent
. (Join-Path $base 'AzureLocalDataUpdate.ps1')
. (Join-Path $base 'AzureLocalMoreProbes.ps1')
function Get-SolutionUpdateEnvironment { [pscustomobject]@{ State = 'PreparationFailed'; HealthState = 'Failure' } }
function Get-SolutionUpdate { @() }
function Get-ActionPlanInstances { @() }
function Assert($Condition, $Message) { if (-not $Condition) { throw "Assertion failed: $Message" } }
function Expect-Failure($Block, $Message) { $failed = $false; try { & $Block | Out-Null } catch { $failed = $true }; Assert $failed $Message }
function Read-Items($p) { @((Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) | ForEach-Object { $_ }) }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('data-fixture-' + [guid]::NewGuid().ToString('N'))
$root = Join-Path $temp 'HealthCheck'
$dir = Join-Path $root 'System'
try {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $name = 'HealthCheckResult.EnvironmentChecker.20261229.json'
    $path = Join-Path $dir $name
    $text = '[{"Title":"CPU","Status":"FAILURE","Severity":"CRITICAL","TargetResourceName":"cluster","AdditionalData":{"Status":"FAILURE"}},{"Title":"Url","Status":1,"Severity":2,"TargetResourceName":"https://a"},{"Title":"Other","Status":"FAILURE","Severity":"CRITICAL","TargetResourceName":"x"}]'
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UnicodeEncoding($false, $true)))
    $original = [IO.File]::ReadAllBytes($path)
    $time = [IO.File]::GetLastWriteTimeUtc($path)
    function Pick($i, $title, $target) { [pscustomobject]@{ scope = 'System'; fileName = $name; fileHash = (Get-FileHash $path).Hash; itemIndex = $i; title = $title; target = $target } }

    Expect-Failure { & $dataUpdateScript @((Pick 0 'CPU' 'cluster'), (Pick 1 'Wrong' 'https://a')) '' $root $false } 'one mismatch rejects all'
    Assert ((Get-FileHash $path).Hash -eq (Pick 0 'CPU' 'cluster').fileHash -and [IO.File]::ReadAllBytes($path).Length -eq $original.Length) 'nothing written'

    $result = & $dataUpdateScript @((Pick 0 'CPU' 'cluster'), (Pick 1 'Url' 'https://a')) 'lab reviewed' $root $false
    $changed = Read-Items $path
    Assert ($result.count -eq 2) 'two records'
    Assert ($changed[0].Status -ceq 'SUCCESS' -and $changed[0].AdditionalData.Status -ceq 'FAILURE' -and $changed[1].Status -eq 0 -and $changed[2].Status -ceq 'FAILURE') 'only selected status changed'
    $bytes = [IO.File]::ReadAllBytes($path)
    Assert ($bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE -and [IO.File]::GetLastWriteTimeUtc($path) -eq $time) 'encoding and time retained'
    $manifest = Get-Content (Get-ChildItem (Join-Path $temp 'HealthCheckBackup-ToolTest') -Recurse -Filter manifest.json).FullName -Raw | ConvertFrom-Json
    Assert ($manifest.reason -eq 'lab reviewed' -and $manifest.count -eq 2 -and (Get-FileHash $path).Hash -eq $manifest.files[0].hashAfter) 'manifest'
    Assert ([Convert]::ToBase64String([IO.File]::ReadAllBytes($manifest.files[0].backup)) -eq [Convert]::ToBase64String($original)) 'original backup retained'

    Expect-Failure { & $dataUpdateScript @((Pick 0 'CPU' 'cluster')) '' $root $false } 'passed record rejected'
    $stale = Pick 2 'Other' 'x'; $stale.fileHash = 'A' * 64
    Expect-Failure { & $dataUpdateScript @($stale) '' $root $false } 'stale file rejected'
    $bad = Pick 2 'Other' 'x'; $bad.fileName = '..\bad.json'
    Expect-Failure { & $dataUpdateScript @($bad) '' $root $false } 'unsafe path rejected'
    function Get-ActionPlanInstances { [pscustomobject]@{ Status = 'Running' } }
    Expect-Failure { & $dataUpdateScript @((Pick 2 'Other' 'x')) '' $root $false } 'busy cluster rejected'

    # every rule has a check, and every extra probe name exists
    $rules = @((Get-Content (Join-Path $base 'rules.json') -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ })
    $code = $moreProbeScript.ToString()
    foreach ($rule in $rules) { Assert ($rule.probe) "probe missing: $($rule.what)"; if ($rule.probe -like 'x-*') { Assert ($code.Contains("'$($rule.probe)' {")) "unknown probe $($rule.probe)" } }
    function Get-HealthFault { [pscustomobject]@{ FaultType = 'Microsoft.Health.FaultType.Test.Active'; Reason = 'still there' } }
    $rows = @(& $moreProbeScript 'x-fault' @('Microsoft.Health.FaultType.Test.Active', 'Microsoft.Health.FaultType.Test.Gone', 'Something'))
    Assert (-not $rows[0].ok -and -not $rows[0].unknown -and $rows[1].ok -and $rows[2].unknown) 'fault probe verdicts'
    # a record of one node is re-checked on that node only, comparisons still use every node
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $base 'AzureLocalTasks.ps1'), [ref]$null, [ref]$null)
    $worker = $ast.Find({ param($a) $a -is [Management.Automation.Language.AssignmentStatementAst] -and $a.Left.Extent.Text -eq '$taskWorker' }, $true)
    $worker = [scriptblock]::Create($worker.Right.Extent.Text.Trim().TrimStart('{').TrimEnd('}'))
    function New-PSSession { param($ComputerName) $ComputerName }
    function Remove-PSSession { param([Parameter(ValueFromPipeline = $true)] $Session) }
    function Invoke-Command { param($Session, $ScriptBlock, $ArgumentList) [pscustomobject]@{ node = ($Session -split '\.')[0]; ok = $true; detail = 'x'; total = 0; free = 0 } }
    function Run-Recheck($probe, $node) { & $worker 'recheck' ([pscustomobject]@{ probe = $probe; node = $node; urls = @('https://a') }) @('NODE03.example', 'NODE04.example') $null '' '' '' '' '' }
    $one = Run-Recheck 'url' 'NODE04'
    Assert (@($one.rows).Count -eq 1 -and $one.rows[0].node -eq 'NODE04' -and $one.complete) 'one node only'
    Assert (@((Run-Recheck 'url' '').rows).Count -eq 2) 'no node: all nodes'
    Assert (@((Run-Recheck 'url' 'CLUSTER1').rows).Count -eq 2) 'cluster record: all nodes'
    Assert (@((Run-Recheck 'x-vlan' 'NODE04').rows).Count -eq 2) 'comparison: all nodes'
    # pool usage: up to 80 % is a warning that can be accepted, above it stays NG
    $pool = 'Microsoft.Health.FaultType.StoragePool.PoolCapacityThresholdExceeded'
    function Get-HealthFault { [pscustomobject]@{ FaultType = $pool; Reason = 'capacity' } }
    foreach ($case in @(@(75, $true), @(80, $true), @(81, $false), @(96, $false))) {
        $script:used = $case[0]
        function Get-StoragePool { [pscustomobject]@{ FriendlyName = 'P'; AllocatedSize = $script:used; Size = 100 } }
        $row = @(& $moreProbeScript 'x-fault' @($pool))[0]
        Assert (-not $row.ok -and $row.warn -eq $case[1]) "pool $($case[0]) %"
    }
    $fn = $ast.Find({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Approve-Warning' }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    function Add-Record($r) {}
    $rechecks = @{ w = [pscustomobject]@{ id = 'w'; what = 'w'; ok = $false; warn = $true; accepted = $false }; n = [pscustomobject]@{ id = 'n'; what = 'n'; ok = $false; warn = $false; accepted = $false } }
    Assert (-not (Approve-Warning ([pscustomobject]@{ id = 'w' }))) 'confirmation required'
    Assert (-not (Approve-Warning ([pscustomobject]@{ id = 'n'; confirmed = $true }))) 'NG cannot be accepted'
    Assert ((Approve-Warning ([pscustomobject]@{ id = 'w'; confirmed = $true })) -and $rechecks.w.ok -and $rechecks.w.accepted) 'warning accepted'
    # an update list that could not be read keeps the previous one
    $server = [Management.Automation.Language.Parser]::ParseFile((Join-Path $base 'AzureLocalCollectorServer.ps1'), [ref]$null, [ref]$null)
    . ([scriptblock]::Create($server.Find({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Restore-Unread' }, $true).Extent.Text))
    $now = [pscustomobject]@{ updates = @(); environment = $null; errors = @([pscustomobject]@{ section = 'updates' }) }
    Restore-Unread $now '{"updates":[{"version":"1"}],"environment":{"state":"x"}}'
    Assert (@($now.updates).Count -eq 1 -and $now.updatesStale -and $null -eq $now.environment) 'previous list kept'
    $none = [pscustomobject]@{ updates = @(); environment = $null; errors = @() }
    Restore-Unread $none '{"updates":[{"version":"1"}]}'
    Assert (@($none.updates).Count -eq 0) 'a really empty list stays empty'
    Write-Output 'Data update fixtures passed.'
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
