$ErrorActionPreference = 'Stop'
$collector = Join-Path (Split-Path $PSScriptRoot -Parent) 'Collect-AzureLocalSnapshot.ps1'
$outputs = New-Object System.Collections.ArrayList
function New-CollectorFixtureOutput {
    $path = Join-Path $PSScriptRoot ('collector-output-' + [guid]::NewGuid().ToString('N') + '.json')
    [void] $outputs.Add($path)
    return $path
}
$global:collectorEmpty = $false
$global:collectorBusy = 1
function Start-Sleep { param($Seconds) }
$global:collectorRunFailure = $false
$global:collectorNoRuns = $false
$global:collectorLcmAvailable = $false
$global:collectorDefinitionReads = 0
$global:collectorValidatorInvocations = 0

function Assert($Condition, $Message) {
    if (-not $Condition) { throw "Assertion failed: $Message" }
}
function Get-SolutionUpdateEnvironment {
    [CmdletBinding()] param()
    if ($global:collectorEmpty) { throw 'environment unavailable' }
    [pscustomobject]@{
        Name = 'environment'; ResourceId = '/environment/one'; State = 'Ready'; HealthState = 'Success'
        CurrentVersion = [version]'10.2.3.4'; CurrentSbeVersion = '5.6.7'
        LastChecked = [datetime]::SpecifyKind([datetime]'2026-12-02T03:04:05', 'Utc')
        HealthCheckDate = [datetime]::SpecifyKind([datetime]'2026-12-01', 'Utc')
        HealthCheckResult = @([pscustomobject]@{ Name = 'EnvCheck'; Status = 'Success' })
    }
}
function Get-SolutionUpdate {
    [CmdletBinding()] param()
    if ($global:collectorBusy -gt 0) { $global:collectorBusy--; throw 'A request for this resource from this client is already in progress.' }
    if ($global:collectorEmpty) { return }
    [pscustomobject]@{
        Name = 'update-one'; Id = '/update/one'; DisplayName = 'Update One'; Version = '1.2'
        State = 'Available'; HealthState = 'Warning'
        HealthCheckResult = @(
            [pscustomobject]@{ Name = 'SuccessCheck'; Status = 'Success'; AdditionalData = @{ password = 'hidden'; Safe = 'visible' } },
            [pscustomobject]@{ Name = 'WarningCheck'; Status = 'Warning'; Description = 'token=secret-value' }
        )
    }
}
function Get-SolutionUpdateRun {
    [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)] $Update)
    process {
        if ($null -eq $Update -or $Update.Name -ne 'update-one' -or $Update.Id -ne '/update/one') { throw 'incorrect piped update' }
        if ($global:collectorRunFailure) { throw 'runs unavailable' }
        if ($global:collectorNoRuns) { return }
        [pscustomobject]@{
            Name = 'Run One'; ResourceId = '/run/one'; State = 'InProgress'; Status = 'InProgress'
            TimeStarted = [datetime]::SpecifyKind([datetime]'2026-12-03T03:04:05', 'Utc')
            Duration = [timespan]::FromMinutes(15)
            LastUpdatedTime = [datetime]::SpecifyKind([datetime]'2026-12-03T03:19:05', 'Utc')
            Steps = @([pscustomobject]@{ Name = 'Child'; Status = 'Success'; Steps = @() })
            Progress = [pscustomobject]@{
                Name = 'Progress'; Status = 'InProgress'
                StartTimeUtc = [datetime]::SpecifyKind([datetime]'2026-12-03T03:04:05', 'Utc')
                Steps = @([pscustomobject]@{ Name = 'Nested'; Status = 'Success' })
            }
        }
    }
}
function Get-SolutionHealthSummary {
    [CmdletBinding()] param([switch] $Detailed, [switch] $IncludeInformational)
    if (-not $Detailed -or -not $IncludeInformational) { throw 'expected both switches' }
    [pscustomobject]@{ Status = 'Warning'; Info = $($d = New-Object 'System.Collections.Generic.Dictionary[string,string]'; $d['note'] = 'details'; $d['token'] = 'hidden'; ,$d); Results = @([pscustomobject]@{ Name = 'SummaryCheck'; Status = 'Success' }) }
}
function Get-ClusterNode { [CmdletBinding()] param(); throw 'node unavailable' }
function Get-VirtualDisk { [CmdletBinding()] param(); [pscustomobject]@{ FriendlyName = 'disk'; HealthStatus = 'Healthy'; OperationalStatus = @('Detached'); DetachedReason = 'By Policy'; IsManualAttach = $false } }
function Get-StoragePool { [CmdletBinding()] param(); return }
function Get-StorageJob { [CmdletBinding()] param(); [pscustomobject]@{ Name = 'job'; JobState = 'Running'; PercentComplete = 20 } }
function Test-Validator { $global:collectorValidatorInvocations++ }
function Get-Command {
    [CmdletBinding()] param([string] $Name, [string] $Module, [switch] $Syntax)
    if ($Module) {
        if ($Syntax) { return 'Test-Validator [-Example]' }
        if ($Module -eq 'Microsoft.AzureStack.Lcm.PowerShell' -and -not $global:collectorLcmAvailable) { return }
        $names = if ($Module -eq 'AzStackHci.EnvironmentChecker') {
            @('Test-Validator','Test-LongValidator','Test-Compiled','Test-NotExported','Test-Unrequested')
        } else { @('Test-OtherModule') }
        $exports = @{}
        foreach ($fixtureName in $names) { if ($fixtureName -ne 'Test-NotExported') { $exports[$fixtureName] = $true } }
        foreach ($fixtureName in $names) {
            $type = if ($fixtureName -eq 'Test-Compiled') { 'Cmdlet' } else { 'Function' }
            $item = [pscustomobject]@{
                Name = $fixtureName; CommandType = $type; Source = $Module
                Version = '1.0'; Module = [pscustomobject]@{ Name = $Module; Path = 'C:\Example\module.psm1'; ExportedFunctions = $exports }
            }
            $item | Add-Member -MemberType ScriptProperty -Name Definition -Value {
                $global:collectorDefinitionReads++
                if ($this.Name -eq 'Test-Validator') { return 'param() # password=fixture-secret; harmless body' }
                if ($this.Name -eq 'Test-LongValidator') { return ([string][char]0x3042 * 6000) }
                throw ('Unexpected definition access: ' + $this.Name)
            }
            $item
        }
    }
    else { Microsoft.PowerShell.Core\Get-Command -Name $Name -ErrorAction Stop }
}
function Get-Help {
    [CmdletBinding()] param([string] $Name)
    [pscustomobject]@{ Synopsis = 'Fixture synopsis'; Description = 'Fixture description' }
}

try {
    $output = New-CollectorFixtureOutput
    & $collector -OutputPath $output
    $data = Get-Content -Raw -Encoding UTF8 -LiteralPath $output | ConvertFrom-Json
    Assert ($data.schemaVersion -eq '1.0') 'schema version'
    Assert ($data.environment.resourceId -eq '/environment/one') 'environment resource ID'
    Assert ($data.environment.currentVersion -eq '10.2.3.4') 'environment current version'
    Assert ($data.environment.currentSbeVersion -eq '5.6.7') 'environment SBE version'
    Assert ($data.environment.lastChecked -eq '2026-12-02T03:04:05.0000000Z') 'environment last checked'
    Assert ($data.environment.state -eq 'Ready' -and $data.environment.healthState -eq 'Success') 'environment state'
    Assert ($data.environment.healthCheckResult -is [array] -and $data.environment.healthCheckResult.Count -eq 1 -and $data.environment.healthCheckResult[0].Name -eq 'EnvCheck') 'environment singleton success check'
    Assert ($data.environment.healthCheckDate -eq '2026-12-01T00:00:00.0000000Z') 'UTC source time retained'
    Assert ($data.updates -is [array] -and $data.updates.Count -eq 1) 'one update remains an array'
    Assert ($data.updates[0].healthCheckResult.Count -eq 2) 'success and warning checks retained'
    Assert ($data.updates[0].healthCheckResult[0].AdditionalData.Safe -eq 'visible') 'safe additional data retained'
    Assert ($null -eq $data.updates[0].healthCheckResult[0].AdditionalData.password) 'sensitive property omitted'
    Assert ($data.updates[0].healthCheckResult[1].Description -notmatch 'secret-value') 'secret text redacted'
    Assert ($data.updates[0].runs -is [array] -and $data.updates[0].runs.Count -eq 1) 'singleton runs array'
    $run = $data.updates[0].runs[0]
    Assert ($run.ResourceId -eq '/run/one' -and $run.State -eq 'InProgress') 'run identity and active state'
    Assert ($run.TimeStarted -eq '2026-12-03T03:04:05.0000000Z') 'run start time'
    Assert ($run.Duration -eq '00:15:00') 'run duration'
    Assert ($run.LastUpdatedTime -eq '2026-12-03T03:19:05.0000000Z') 'run last updated time'
    Assert ($run.Steps -is [array] -and $run.Steps[0].Name -eq 'Child' -and $run.Steps[0].Steps -is [array] -and $run.Steps[0].Steps.Count -eq 0) 'per-update recursive steps arrays'
    Assert ($run.Progress.Steps -is [array] -and $run.Progress.Steps[0].Name -eq 'Nested') 'nested run progress'
    Assert ($run.Progress.Status -eq 'InProgress' -and $run.Progress.StartTimeUtc -eq '2026-12-03T03:04:05.0000000Z') 'progress state and timestamp'
    Assert ($data.healthSummary.results.Count -eq 1) 'detailed health summary'
    Assert ($data.healthSummary.info.note -eq 'details' -and $null -eq $data.healthSummary.info.token) 'generic dictionary info converted'
    Assert ($data.telemetryProvenance.healthSummary.includeInformational) 'summary switch provenance'
    Assert ($data.clusterNodes -is [array] -and $data.clusterNodes.Count -eq 0) 'failed cluster is empty array'
    Assert ($data.telemetryProvenance.clusterNodes.status -eq 'failed') 'failed cluster not healthy'
    Assert (@($data.errors | Where-Object { $_.section -eq 'clusterNodes' -and $_.message -match 'Get-ClusterNode' }).Count -eq 1) 'cluster error includes command'
    Assert ($data.storagePools -is [array] -and $data.storagePools.Count -eq 0) 'empty storage pools array'
    Assert ($data.virtualDisks -is [array] -and $data.virtualDisks.Count -eq 1) 'single disk array'
    Assert ($data.virtualDisks[0].DetachedReason -eq 'By Policy' -and $data.virtualDisks[0].IsManualAttach -ceq $false) 'disk attachment policy'
    Assert ($data.validators.Count -eq 5 -and $data.validators[0].synopsis -eq 'Fixture synopsis') 'validator metadata'
    Assert ($null -eq $data.validators[0].PSObject.Properties['definition'] -and $global:collectorDefinitionReads -eq 0) 'default omits definitions without reading them'
    Assert ($data.telemetryProvenance.validatorMetadataContext.targetUpdatePackage -eq 'unknown') 'target package provenance unknown'
    Assert ($data.telemetryProvenance.'validators.Microsoft.AzureStack.Lcm.PowerShell'.status -eq 'failed') 'missing module recorded'
    $global:collectorRunFailure = $true
    $output = New-CollectorFixtureOutput
    & $collector -OutputPath $output
    $data = Get-Content -Raw -Encoding UTF8 -LiteralPath $output | ConvertFrom-Json
    Assert ($data.updates[0].runs -is [array] -and $data.updates[0].runs.Count -eq 0) 'failed runs remain empty array'
    Assert ($data.telemetryProvenance.'updates[0].runs'.status -eq 'failed') 'run failure recorded independently'
    Assert (@($data.errors | Where-Object { $_.section -eq 'updates[0].runs' -and $_.message -match 'Get-SolutionUpdateRun' -and $_.message -match 'runs unavailable' }).Count -eq 1) 'run command and error recorded'
    Assert ($data.updates[0].healthCheckResult.Count -eq 2) 'run failure retains update health'
    $global:collectorRunFailure = $false
    $global:collectorNoRuns = $true
    $output = New-CollectorFixtureOutput
    & $collector -OutputPath $output
    $data = Get-Content -Raw -Encoding UTF8 -LiteralPath $output | ConvertFrom-Json
    Assert ($data.updates[0].runs -is [array] -and $data.updates[0].runs.Count -eq 0) 'successful empty runs array'
    Assert ($data.telemetryProvenance.'updates[0].runs'.status -eq 'succeeded') 'empty runs distinguished from failure'
    $global:collectorEmpty = $true
    $output = New-CollectorFixtureOutput
    & $collector -OutputPath $output
    $data = Get-Content -Raw -Encoding UTF8 -LiteralPath $output | ConvertFrom-Json
    Assert ($null -eq $data.environment) 'failed environment is null'
    Assert ($data.updates -is [array] -and $data.updates.Count -eq 0) 'empty updates array'
    Assert ($data.telemetryProvenance.environment.status -eq 'failed') 'environment failure provenance'
    Assert (@($data.errors | Where-Object { $_.section -eq 'environment' -and $_.message -match 'Get-SolutionUpdateEnvironment' -and $_.message -match 'environment unavailable' }).Count -eq 1) 'environment command and error recorded'
    $global:collectorLcmAvailable = $true
    $output = New-CollectorFixtureOutput
    & $collector -OutputPath $output -InspectValidator @('Test-Validator','test-validator','Test-LongValidator','Test-Compiled','Test-NotExported','Test-OtherModule','Test-Missing','Test-*','Microsoft.AzureStack.Lcm.PowerShell\Test-OtherModule')
    $data = Get-Content -Raw -Encoding UTF8 -LiteralPath $output | ConvertFrom-Json
    $normal = @($data.validators | Where-Object { $_.name -eq 'Test-Validator' })[0]
    $long = @($data.validators | Where-Object { $_.name -eq 'Test-LongValidator' })[0]
    $compiled = @($data.validators | Where-Object { $_.name -eq 'Test-Compiled' })[0]
    $unexported = @($data.validators | Where-Object { $_.name -eq 'Test-NotExported' })[0]
    $other = @($data.validators | Where-Object { $_.name -eq 'Test-OtherModule' })[0]
    $unrequested = @($data.validators | Where-Object { $_.name -eq 'Test-Unrequested' })[0]
    Assert ($normal.definition -match 'harmless body' -and $normal.definition -notmatch 'fixture-secret' -and -not $normal.sourceTruncated) 'requested source redacted'
    Assert ($long.sourceTruncated -and [Text.Encoding]::UTF8.GetByteCount($long.definition) -le 16384) 'definition capped by UTF-8 bytes'
    Assert ($null -eq $compiled.definition -and $compiled.sourceUnavailableReason -match 'not a PowerShell function') 'compiled cmdlet unavailable'
    Assert ($null -eq $unexported.definition -and $unexported.sourceUnavailableReason -match 'exported') 'non-exported function unavailable'
    Assert ($null -eq $other.definition -and $other.sourceUnavailableReason -match 'does not belong') 'other module unavailable'
    Assert ($null -eq $unrequested.PSObject.Properties['definition']) 'unrequested source omitted'
    Assert (@($data.errors | Where-Object { $_.section -eq 'validators.inspect.Test-Missing' -and $_.message -match 'not found' }).Count -eq 1) 'missing function error'
    Assert (@($data.errors | Where-Object { $_.section -eq 'validators.inspect.Test-*' -and $_.message -match 'without wildcards' }).Count -eq 1) 'wildcard rejected'
    Assert (@($data.errors | Where-Object { $_.section -eq 'validators.inspect.Microsoft.AzureStack.Lcm.PowerShell\Test-OtherModule' -and $_.message -match 'not found' }).Count -eq 1) 'module-qualified request cannot widen scope'
    foreach ($name in @('Test-Compiled','Test-NotExported','Test-OtherModule')) {
        Assert (@($data.errors | Where-Object { $_.section -eq ('validators.inspect.' + $name) }).Count -eq 1) 'unavailable source error recorded'
    }
    Assert ($data.telemetryProvenance.validatorSourceInspection.status -eq 'partial') 'inspection failures recorded'
    Assert ($global:collectorDefinitionReads -eq 2 -and $global:collectorValidatorInvocations -eq 0) 'only requested allowed definitions read and no function executed'
    Write-Output 'Collector fixtures passed.'
} finally {
    foreach ($path in $outputs) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}
