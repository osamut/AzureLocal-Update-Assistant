[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string] $OutputPath,
    [string[]] $InspectValidator,

    [switch] $SkipValidators
)

# This script only discovers commands and reads state; it never runs a validator.
$ErrorActionPreference = 'Stop'
$errors = New-Object System.Collections.ArrayList
$provenance = [ordered]@{}
$sensitiveName = '(?i)password|passwd|pwd|secret|credential|token|authorization|private.?key|api.?key|access.?key|shared.?key|connection.?string|sas.?key|signature|^sig$'

function Protect-Text {
    param($Value, [int] $Limit = 2048)
    if ($null -eq $Value) { return $null }
    $text = [string] $Value
    $text = $text -replace '(?i)(password|passwd|pwd|secret|credential|token|authorization|private.?key|api.?key|access.?key|shared.?key|connection.?string|sas.?key|signature|sig)\s*[:=]\s*("[^"]*"|''[^'']*''|[^\s,;&]+)', '$1=[REDACTED]'
    $text = $text -replace '(?i)\bBearer\s+[^\s,;]+', 'Bearer [REDACTED]'
    if ($text.Length -gt $Limit) { return $text.Substring(0, $Limit) + ' [truncated]' }
    return $text
}

function Get-Field {
    param($Object, [string[]] $Names)
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        if ($Object -is [System.Collections.IDictionary]) {
            if (@($Object.Keys) -contains $name) { return $Object[$name] }
        } else {
            $property = $Object.PSObject.Properties[$name]
            if ($null -ne $property) { return $property.Value }
        }
    }
    return $null
}

function Convert-Primitive {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return $Value.ToString('o') }
        return $Value.ToUniversalTime().ToString('o')
    }
    if ($Value -is [timespan]) { return $Value.ToString('c') }
    if ($Value -is [version]) { return $Value.ToString() }
    if ($Value -is [bool] -or $Value -is [byte] -or $Value -is [int16] -or
        $Value -is [int32] -or $Value -is [int64] -or $Value -is [decimal] -or
        $Value -is [double] -or $Value -is [single]) { return $Value }
    if ($Value -is [string] -or $Value -is [char] -or $Value -is [enum] -or $Value -is [guid]) {
        return Protect-Text $Value
    }
    return $null
}

function Convert-AdditionalData {
    param($Value, [int] $Depth = 0)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Security.SecureString] -or $Value -is [System.Management.Automation.PSCredential]) { return '[REDACTED]' }
    if ($Value -is [string] -or $Value -is [ValueType]) { return Convert-Primitive $Value }
    if ($Depth -ge 3) { return '[depth limit]' }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [System.Collections.IDictionary] -and $Value -isnot [pscustomobject]) {
        $items = New-Object System.Collections.ArrayList
        foreach ($item in $Value) {
            if ($items.Count -ge 50) { [void] $items.Add('[truncated]'); break }
            [void] $items.Add((Convert-AdditionalData $item ($Depth + 1)))
        }
        return ,$items.ToArray()
    }
    $result = [ordered]@{}
    if ($Value -is [System.Collections.IDictionary]) {
        $names = @($Value.Keys)
    } else {
        $names = @($Value.PSObject.Properties | Where-Object { $_.MemberType -match 'Property' } | ForEach-Object { $_.Name })
    }
    $count = 0
    foreach ($name in $names) {
        if ([string] $name -match $sensitiveName) { continue }
        if ($count -ge 30) { $result['_truncated'] = $true; break }
        $result[[string] $name] = Convert-AdditionalData (Get-Field $Value @([string] $name)) ($Depth + 1)
        $count++
    }
    return $result
}

function Convert-HealthResult {
    param($Item)
    $result = [ordered]@{}
    foreach ($field in @('Name','Status','Severity','DisplayName','Title','Description','Remediation',
                         'TargetResourceID','TargetResourceName','Timestamp','HealthCheckSource')) {
        $result[$field] = Convert-Primitive (Get-Field $Item @($field))
    }
    $result['AdditionalData'] = Convert-AdditionalData (Get-Field $Item @('AdditionalData'))
    return $result
}

function Convert-Progress {
    param($Item, [int] $Depth = 0)
    $result = [ordered]@{}
    foreach ($field in @('Name','Status','StartTimeUtc','EndTimeUtc','LastUpdatedTimeUtc','ErrorMessage')) {
        $result[$field] = Convert-Primitive (Get-Field $Item @($field))
    }
    $steps = @()
    if ($Depth -lt 8) {
        $steps = @(foreach ($step in @(Get-Field $Item @('Steps'))) {
            if ($null -ne $step) { Convert-Progress $step ($Depth + 1) }
        })
    } elseif ($null -ne (Get-Field $Item @('Steps'))) {
        $result['stepsTruncated'] = $true
    }
    $result['Steps'] = $steps
    return $result
}

function Add-CollectionError {
    param([string] $Section, [string] $Command, $ErrorRecord)
    $message = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        $ErrorRecord.Exception.Message
    } else { [string] $ErrorRecord }
    [void] $errors.Add([ordered]@{ section = $Section; message = (Protect-Text ($Command + ': ' + $message)) })
}

function Invoke-Collection {
    param([string] $Section, [string] $Command, [scriptblock] $Action)
    $entry = [ordered]@{ command = $Command; collectedAtUtc = $null; status = 'failed' }
    $provenance[$Section] = $entry
    try {
        for ($try = 1; ; $try++) {
            try { $items = @(& $Action); break }
            catch { if ($try -ge 8 -or "$($_.Exception.Message)" -notmatch 'already in progress') { throw }; Start-Sleep -Seconds 4 }
        }
        $entry.status = 'succeeded'
        return ,$items
    } catch {
        Add-CollectionError $Section $Command $_
        return ,@()
    } finally {
        $entry.collectedAtUtc = [datetime]::UtcNow.ToString('o')
    }
}

function Convert-Update {
    param($Item)
    return [ordered]@{
        resourceId = Convert-Primitive (Get-Field $Item @('ResourceId','Id'))
        displayName = Convert-Primitive (Get-Field $Item @('DisplayName','Name'))
        version = Convert-Primitive (Get-Field $Item @('Version'))
        state = Convert-Primitive (Get-Field $Item @('State'))
        healthState = Convert-Primitive (Get-Field $Item @('HealthState'))
        healthCheckDate = Convert-Primitive (Get-Field $Item @('HealthCheckDate'))
        healthCheckResult = @(foreach ($check in @(Get-Field $Item @('HealthCheckResult'))) {
            if ($null -ne $check) { Convert-HealthResult $check }
        })
    }
}

function Convert-Environment {
    param($Item)
    $result = Convert-Update $Item
    foreach ($field in @('CurrentVersion','CurrentSbeVersion','LastChecked')) {
        $name = $field.Substring(0, 1).ToLowerInvariant() + $field.Substring(1)
        $result[$name] = Convert-Primitive (Get-Field $Item @($field))
    }
    return $result
}

function Convert-Run {
    param($Item)
    $result = Convert-Progress $Item
    $result['ResourceId'] = Convert-Primitive (Get-Field $Item @('ResourceId','Id'))
    foreach ($field in @('State','TimeStarted','Duration','LastUpdatedTime')) {
        $result[$field] = Convert-Primitive (Get-Field $Item @($field))
    }
    $progress = Get-Field $Item @('Progress')
    $result['Progress'] = if ($null -ne $progress) { Convert-Progress $progress } else { $null }
    return $result
}

function Convert-Selected {
    param($Item, [string[]] $Fields)
    $result = [ordered]@{}
    foreach ($field in $Fields) {
        $value = Get-Field $Item @($field)
        if ($null -ne $value) {
            if ($value -is [array]) {
                $result[$field] = @(foreach ($element in $value) { Convert-Primitive $element })
            } else {
                $result[$field] = Convert-Primitive $value
            }
        }
    }
    return $result
}

$snapshot = [ordered]@{
    schemaVersion = '1.0'
    capturedAtUtc = [datetime]::UtcNow.ToString('o')
    node = Protect-Text $env:COMPUTERNAME
    environment = $null
    updates = @()
    healthSummary = $null
    clusterNodes = @()
    virtualDisks = @()
    storagePools = @()
    storageJobs = @()
    validators = @()
    errors = @()
    telemetryProvenance = $provenance
}

$environmentItems = Invoke-Collection 'environment' 'Get-SolutionUpdateEnvironment' {
    Get-SolutionUpdateEnvironment -ErrorAction Stop
}
if ($environmentItems.Count -gt 0) {
    try { $snapshot.environment = Convert-Environment $environmentItems[0] }
    catch { $provenance['environment'].status = 'failed'; Add-CollectionError 'environment' 'Convert Get-SolutionUpdateEnvironment result' $_ }
}

$updateItems = Invoke-Collection 'updates' 'Get-SolutionUpdate' { Get-SolutionUpdate -ErrorAction Stop }
$convertedUpdates = New-Object System.Collections.ArrayList
$updateIndex = 0
foreach ($update in $updateItems) {
    $section = 'updates[' + $updateIndex + ']'
    try {
        $converted = Convert-Update $update
        $converted['runs'] = @()
        $runCommand = 'Get-SolutionUpdate | Get-SolutionUpdateRun'
        $runItems = Invoke-Collection ($section + '.runs') $runCommand {
            $update | Get-SolutionUpdateRun -ErrorAction Stop
        }
        try {
            $converted.runs = @(foreach ($run in $runItems) { Convert-Run $run })
        } catch {
            $provenance[$section + '.runs'].status = 'failed'
            Add-CollectionError ($section + '.runs') 'Convert Get-SolutionUpdateRun result' $_
        }
        [void] $convertedUpdates.Add($converted)
    } catch {
        $provenance['updates'].status = 'failed'
        Add-CollectionError $section 'Convert Get-SolutionUpdate result' $_
    }
    $updateIndex++
}
$snapshot.updates = $convertedUpdates.ToArray()

$summaryItems = Invoke-Collection 'healthSummary' 'Get-SolutionHealthSummary' {
    $command = Get-Command Get-SolutionHealthSummary -ErrorAction Stop
    $parameters = @{ ErrorAction = 'Stop' }
    if ($command.Parameters.ContainsKey('Detailed')) { $parameters.Detailed = $true }
    if ($command.Parameters.ContainsKey('IncludeInformational')) { $parameters.IncludeInformational = $true }
    $provenance['healthSummary']['detailed'] = $parameters.ContainsKey('Detailed')
    $provenance['healthSummary']['includeInformational'] = $parameters.ContainsKey('IncludeInformational')
    Get-SolutionHealthSummary @parameters
}
if ($summaryItems.Count -gt 0) {
    try {
        $summary = $summaryItems[0]
        $snapshot.healthSummary = [ordered]@{
            status = Convert-Primitive (Get-Field $summary @('Status','HealthState'))
            info = Convert-AdditionalData (Get-Field $summary @('Info'))
            results = @(foreach ($check in @(Get-Field $summary @('Results','HealthCheckResult'))) {
                if ($null -ne $check) { Convert-HealthResult $check }
            })
        }
    } catch {
        $provenance['healthSummary'].status = 'failed'
        Add-CollectionError 'healthSummary' 'Convert Get-SolutionHealthSummary result' $_
    }
}

foreach ($spec in @(
    @{ Section = 'clusterNodes'; Command = 'Get-ClusterNode'; Fields = @('Name','State','Id','NodeWeight','DynamicWeight') },
    @{ Section = 'virtualDisks'; Command = 'Get-VirtualDisk'; Fields = @('FriendlyName','Name','HealthStatus','OperationalStatus','DetachedReason','IsManualAttach','Size','FootprintOnPool','ResiliencySettingName','UniqueId') },
    @{ Section = 'storagePools'; Command = 'Get-StoragePool'; Fields = @('FriendlyName','Name','HealthStatus','OperationalStatus','Size','AllocatedSize','IsPrimordial','IsReadOnly','UniqueId') },
    @{ Section = 'storageJobs'; Command = 'Get-StorageJob'; Fields = @('Name','JobState','PercentComplete','ElapsedTime','BytesProcessed','BytesTotal','IsBackgroundTask') }
)) {
    $items = Invoke-Collection $spec.Section $spec.Command { & $spec.Command -ErrorAction Stop }
    try { $snapshot[$spec.Section] = @(foreach ($item in $items) { Convert-Selected $item $spec.Fields }) }
    catch { $provenance[$spec.Section].status = 'failed'; Add-CollectionError $spec.Section ('Convert ' + $spec.Command + ' result') $_ }
}

# Latest health check run: which steps ran, how long each took, and every individual check it recorded.
$snapshot['checkRun'] = $null
$snapshot['runHistory'] = @()
$snapshot['sdn'] = $null
try {
    if (Get-Command Get-ActionPlanInstances -ErrorAction SilentlyContinue) {
        $readiness = @(Get-ActionPlanInstances -ErrorAction Stop | Where-Object { "$($_.ActionPlanName)" -match 'Update readiness' } | Sort-Object StartDateTime -Descending)
        $snapshot['runHistory'] = @($readiness | Select-Object -First 8 | ForEach-Object {
            [ordered]@{ name = "$($_.ActionPlanName)"; status = "$($_.Status)"; startUtc = $_.StartDateTime.ToString('s') + 'Z'
                minutes = if ($_.EndDateTime -and $_.EndDateTime -gt $_.StartDateTime) { [math]::Round(($_.EndDateTime - $_.StartDateTime).TotalMinutes, 1) } else { $null } }
        })
        $last = $readiness | Where-Object { "$($_.Status)" -match 'Completed|Failed' } | Select-Object -First 1
        if ($last) {
            $xml = $last.ProgressAsXml
            if (-not $xml) { $xml = (Get-ActionPlanInstance -actionPlanInstanceID $last.InstanceID).ProgressAsXml }
            $steps = @(([xml]$xml).SelectNodes("//Step[starts-with(@Name,'Azure ')]") | Where-Object { $_.GetAttribute('StartTimeUtc') -and $_.GetAttribute('EndTimeUtc') } | ForEach-Object {
                [ordered]@{ name = $_.GetAttribute('Name'); status = $_.GetAttribute('Status')
                    minutes = [math]::Round(([datetimeoffset]$_.GetAttribute('EndTimeUtc') - [datetimeoffset]$_.GetAttribute('StartTimeUtc')).TotalMinutes, 1) }
            })
            $from = [datetime]::SpecifyKind($last.StartDateTime, 'Utc').ToLocalTime()
            $to = [datetime]::SpecifyKind($last.EndDateTime, 'Utc').ToLocalTime().AddMinutes(1)
            $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'AzStackHciEnvironmentChecker'; Id = 17205; StartTime = $from; EndTime = $to } -ErrorAction SilentlyContinue)
            $checks = @(foreach ($event in $events) {
                try { $j = $event.Message | ConvertFrom-Json } catch { continue }
                [ordered]@{ name = "$($j.Name)"; title = "$($j.Title)"; status = "$($j.Status)"; severity = "$($j.Severity)"
                    source = "$($j.HealthCheckSource)"; target = "$($j.TargetResourceName)"; node = "$($j.AdditionalData.Source)" }
            })
            $moduleSeconds = 0; $open = @{}
            foreach ($event in @(Get-WinEvent -FilterHashtable @{ LogName = 'AzStackHciEnvironmentChecker'; StartTime = $from; EndTime = $to } -ErrorAction SilentlyContinue | Sort-Object TimeCreated)) {
                if ($event.Message -match '^(Invoke-\S+) (started|completed)') {
                    if ($Matches[2] -eq 'started') { $open[$Matches[1]] = $event.TimeCreated }
                    elseif ($open[$Matches[1]]) { $moduleSeconds += ($event.TimeCreated - $open[$Matches[1]]).TotalSeconds; $open.Remove($Matches[1]) }
                }
            }
            $snapshot['checkRun'] = [ordered]@{
                name = "$($last.ActionPlanName)"; status = "$($last.Status)"
                startUtc = $last.StartDateTime.ToString('s') + 'Z'; endUtc = $last.EndDateTime.ToString('s') + 'Z'
                minutes = [math]::Round(($last.EndDateTime - $last.StartDateTime).TotalMinutes, 1)
                validatorMinutes = [math]::Round($moduleSeconds / 60, 1)
                steps = $steps; checks = $checks
            }
        }
    }
} catch { Add-CollectionError 'checkRun' 'Get-ActionPlanInstances / environment checker events' $_ }
try {
    $flag = Get-Cluster -ErrorAction Stop | Get-ClusterParameter -Name FCNCInstallFlag -ErrorAction SilentlyContinue
    $groups = @(Get-ClusterGroup -ErrorAction Stop)
    $snapshot['sdn'] = [ordered]@{
        fcncInstallFlag = if ($flag) { "$($flag.Value)" } else { $null }
        fcncGroups = @($groups | Where-Object { $_.Name -match '^(ApiService|ControllerService|FnmService|FirewallService|GatewayManager|SlbManagerService|ServiceInsertion|VSwitchService)$' } | ForEach-Object { "$($_.Name)" })
    }
} catch { Add-CollectionError 'sdn' 'Get-ClusterParameter FCNCInstallFlag' $_ }
# Failed individual checks recorded on this node in the last 14 days.
$snapshot['failureHistory'] = @()
try {
    $past = @(Get-WinEvent -FilterHashtable @{ LogName = 'AzStackHciEnvironmentChecker'; Id = 17205; StartTime = (Get-Date).AddDays(-14) } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match '"Status":\s+[1-9]' } | Select-Object -First 3000)
    $snapshot['failureHistory'] = @(foreach ($event in $past) {
        try { $j = $event.Message | ConvertFrom-Json } catch { continue }
        [ordered]@{ title = "$($j.Title)"; target = "$($j.TargetResourceName)"; severity = "$($j.Severity)"; node = "$($j.AdditionalData.Source)"
            atUtc = $event.TimeCreated.ToUniversalTime().ToString('s') + 'Z'; origin = 'official' }
    })
} catch { Add-CollectionError 'failureHistory' 'Get-WinEvent AzStackHciEnvironmentChecker' $_ }

# Full result list of the newest health check run (every item, including passed ones).
$snapshot['checkFiles'] = $null
try {
    $root = Join-Path $env:SystemDrive 'ClusterStorage\Infrastructure_1\Shares\SU1_Infrastructure_1\Updates\HealthCheck'
    if (Test-Path -LiteralPath $root) {
        $latest = Get-ChildItem -LiteralPath $root -Recurse -Filter 'HealthCheckResult.EnvironmentChecker.*.json' | Sort-Object Name -Descending | Select-Object -First 1
        if ($latest) {
            $results = @(foreach ($kind in 'CheckCloudHealth', 'EnvironmentChecker') {
                $path = Join-Path $latest.DirectoryName ($latest.Name -replace 'EnvironmentChecker', $kind)
                if (-not (Test-Path -LiteralPath $path)) { continue }
                $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
                $data = @((Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ })
                if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hash) { throw "Health check file changed while reading: $path" }
                for ($index = 0; $index -lt $data.Count; $index++) {
                    $i = $data[$index]
                    $failed = "$($i.Status)" -notmatch '^(SUCCESS|0)$'
                    $detail = if ($failed) { $text = "$($i.Description) $($i.AdditionalData.Detail) $($i.AdditionalData.ExceptionMessage)"; Protect-Text $text.Substring(0, [Math]::Min(600, $text.Length)) } else { '' }
                    [ordered]@{ kind = $kind; title = "$($i.Title)"; status = "$($i.Status)"; severity = "$($i.Severity)"; target = "$($i.TargetResourceName)"; node = "$($i.AdditionalData.Source)"; detail = $detail
                        fileName = [IO.Path]::GetFileName($path); fileHash = $hash; itemIndex = $index }
                }
            })
            $snapshot['checkFiles'] = [ordered]@{ scope = $latest.Directory.Name; finishedUtc = $latest.LastWriteTimeUtc.ToString('o'); results = $results }
        }
    }
} catch { Add-CollectionError 'checkFiles' 'HealthCheck result files' $_ }
# Shows whether result files are still rewritten by the tool's test-only function.
$snapshot['testOverride'] = $null
try {
    $backup = Join-Path $env:SystemDrive 'ClusterStorage\Infrastructure_1\Shares\SU1_Infrastructure_1\Updates\HealthCheckBackup-ToolTest'
    foreach ($m in @(Get-ChildItem -LiteralPath $backup -Recurse -Filter manifest.json -ErrorAction SilentlyContinue | Sort-Object FullName -Descending)) {
        $manifest = Get-Content -LiteralPath $m.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $live = @($manifest.files | Where-Object { (Test-Path -LiteralPath $_.path) -and (Get-FileHash -LiteralPath $_.path).Hash -eq $_.hashAfter })
        if ($live) { $snapshot['testOverride'] = [ordered]@{ atUtc = "$($manifest.atUtc)"; count = $manifest.count; titles = @($manifest.titles) }; break }
    }
} catch { Add-CollectionError 'testOverride' 'HealthCheck backup manifest' $_ }

$validators = New-Object System.Collections.ArrayList
$validatorCommands = New-Object System.Collections.ArrayList
$validatorModules = @('AzStackHci.EnvironmentChecker','Microsoft.AzureStack.Lcm.PowerShell')
if ($SkipValidators) { $validatorModules = @() }
foreach ($moduleName in $validatorModules) {
    $section = 'validators.' + $moduleName
    $commands = Invoke-Collection $section ('Get-Command -Module ' + $moduleName) {
        $found = @(Get-Command -Module $moduleName -ErrorAction Stop)
        if ($found.Count -eq 0) { throw 'No commands found for this module.' }
        $found
    }
    foreach ($command in $commands) {
        $syntax = $null
        $synopsis = $null
        $description = $null
        try {
            $syntax = Protect-Text ((@(Get-Command -Name $command.Name -Module $moduleName -Syntax -ErrorAction Stop) | Out-String).Trim()) 12000
        } catch { Add-CollectionError $section ('Get-Command -Syntax ' + $command.Name) $_; $provenance[$section].status = 'partial' }
        try {
            $help = Get-Help -Name ($moduleName + '\' + $command.Name) -ErrorAction Stop
            $synopsis = Protect-Text (Get-Field $help @('Synopsis'))
            $description = Protect-Text ((@((Get-Field $help @('Description'))) | Out-String).Trim()) 4096
        } catch { Add-CollectionError $section ('Get-Help ' + $command.Name) $_; $provenance[$section].status = 'partial' }
        $validator = [ordered]@{
            name = Protect-Text $command.Name
            commandType = Protect-Text $command.CommandType
            source = Protect-Text $command.Source
            version = Protect-Text $command.Version
            sourcePath = Protect-Text (Get-Field $command.Module @('Path'))
            syntax = $syntax
            synopsis = $synopsis
            description = $description
        }
        [void] $validators.Add($validator)
        [void] $validatorCommands.Add(@{ command = $command; module = $moduleName; metadata = $validator })
    }
}
$provenance['validatorMetadataContext'] = [ordered]@{
    scope = 'Installed module command metadata; optional definitions are from the installed module only.'
    targetUpdatePackage = 'unknown'
    warning = 'Redaction is best-effort and cannot guarantee that definitions contain no secrets.'
}
if ($null -ne $InspectValidator -and $InspectValidator.Count -gt 0) {
    $inspection = [ordered]@{
        command = 'Get-Command -Module AzStackHci.EnvironmentChecker (exported function Definition)'
        collectedAtUtc = $null
        status = 'succeeded'
    }
    $provenance['validatorSourceInspection'] = $inspection
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($requested in $InspectValidator) {
        $section = 'validators.inspect.' + (Protect-Text $requested)
        if ([string]::IsNullOrWhiteSpace($requested) -or [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($requested)) {
            Add-CollectionError $section 'Get-Command Definition' 'An exact nonempty function name without wildcards is required.'
            $inspection.status = 'partial'
            continue
        }
        if (-not $seen.Add($requested)) { continue }
        $matchingCommands = @($validatorCommands | Where-Object { $_.command.Name -ieq $requested })
        $allowed = @($matchingCommands | Where-Object { $_.module -eq 'AzStackHci.EnvironmentChecker' })
        $candidates = @(if ($allowed.Count -gt 0) { $allowed } else { $matchingCommands })
        if ($candidates.Count -eq 0) {
            Add-CollectionError $section 'Get-Command Definition' 'The requested exported function was not found.'
            $inspection.status = 'partial'
            continue
        }
        foreach ($candidate in $candidates) {
            $metadata = $candidate.metadata
            $metadata['definition'] = $null
            $metadata['sourceTruncated'] = $false
            try {
                $command = $candidate.command
                if ($candidate.module -ne 'AzStackHci.EnvironmentChecker' -or
                    $command.Source -ne 'AzStackHci.EnvironmentChecker' -or
                    $null -eq $command.Module -or $command.Module.Name -ne 'AzStackHci.EnvironmentChecker') {
                    throw 'Source is unavailable: command does not belong to AzStackHci.EnvironmentChecker.'
                }
                if ([string] $command.CommandType -ne 'Function') {
                    throw 'Source is unavailable: command is not a PowerShell function.'
                }
                $exports = $command.Module.ExportedFunctions
                if ($null -eq $exports -or -not $exports.ContainsKey($command.Name)) {
                    throw 'Source is unavailable: the function could not be verified as exported.'
                }
                $definition = $command.Definition
                if ($null -eq $definition) { throw 'Source is unavailable: the function has no accessible definition.' }
                $definition = Protect-Text $definition ([int]::MaxValue)
                $utf8 = [System.Text.Encoding]::UTF8
                if ($utf8.GetByteCount($definition) -gt 16384) {
                    $low = 0
                    $high = $definition.Length
                    while ($low -lt $high) {
                        $middle = [int] [math]::Ceiling(($low + $high) / 2.0)
                        if ($utf8.GetByteCount($definition.Substring(0, $middle)) -le 16384) { $low = $middle }
                        else { $high = $middle - 1 }
                    }
                    if ($low -gt 0 -and [char]::IsHighSurrogate($definition[$low - 1])) { $low-- }
                    $definition = $definition.Substring(0, $low)
                    $metadata['sourceTruncated'] = $true
                }
                $metadata['definition'] = $definition
            } catch {
                $metadata['sourceUnavailableReason'] = Protect-Text $_.Exception.Message
                Add-CollectionError $section 'Get-Command Definition' $_
                $inspection.status = 'partial'
            }
        }
    }
    $inspection.collectedAtUtc = [datetime]::UtcNow.ToString('o')
}
$snapshot.validators = $validators.ToArray()
$snapshot.errors = $errors.ToArray()

$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$directory = [System.IO.Path]::GetDirectoryName($destination)
if (-not [System.IO.Directory]::Exists($directory)) { throw 'Output directory does not exist.' }
$temporary = [System.IO.Path]::Combine($directory, ('.azurelocal-snapshot-' + [guid]::NewGuid().ToString('N') + '.tmp'))
try {
    $json = ConvertTo-Json -InputObject $snapshot -Depth 20
    $encoding = New-Object System.Text.UTF8Encoding($false)
    $stream = New-Object System.IO.FileStream($temporary, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $writer = New-Object System.IO.StreamWriter($stream, $encoding)
        try { $writer.Write($json) } finally { $writer.Dispose() }
    } finally { $stream.Dispose() }
    if ([System.IO.File]::Exists($destination)) {
        [System.IO.File]::Replace($temporary, $destination, [System.Management.Automation.Language.NullString]::Value)
    } else {
        [System.IO.File]::Move($temporary, $destination)
    }
} finally {
    if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
}
