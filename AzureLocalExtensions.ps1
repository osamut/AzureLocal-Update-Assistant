# Azure Arc extensions on the cluster nodes. Needs an Azure sign-in; tokens stay in this process only.

$azureClientId = '04b07795-8ddb-461a-bbee-02f9e1bf7b46'   # Microsoft Azure CLI public client
$azureScope = 'https://management.azure.com/.default offline_access openid profile'

$extensionWorker = {
    param($Action, $Config, $Token, $Nodes, $Credential, $Request, $Progress, $TestArm, $BackupDir)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $api = 'api-version=2024-07-10'
    function Say($text) { $Progress.message = $text; [void]$Progress.log.Add(('{0}  {1}' -f (Get-Date -Format 'HH:mm:ss'), $text)) }

    if ($Action -eq 'discover') {
        $found = @()
        foreach ($node in $Nodes) {
            $session = $null
            try {
                $open = @{ ComputerName = $node }
                if ($Credential) { $open.Credential = $Credential }
                $session = New-PSSession @open
                # "azcmagent show" only reads. ("azcmagent extension list" restarts the extension service, so it is not used.)
                $found += Invoke-Command -Session $session -ScriptBlock { & "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe" show -j | Out-String | ConvertFrom-Json } | Select-Object tenantId, subscriptionId, resourceGroup, resourceName, location
            } catch { Say "${node}: $($_.Exception.Message)" }
            finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
        }
        if (-not $found) { throw 'ノードから Azure の登録情報を読み取れませんでした' }
        return [pscustomobject]@{ tenant = "$($found[0].tenantId)"; subscription = "$($found[0].subscriptionId)"; resourceGroup = "$($found[0].resourceGroup)"; location = "$($found[0].location)"; machines = @($found | ForEach-Object { "$($_.resourceName)" }) }
    }

    function Arm($method, $path, $body) {
        if ($TestArm) { return (& $TestArm $method $path $body) }
        $call = @{ Method = $method; Uri = "https://management.azure.com$path"; Headers = @{ Authorization = "Bearer $(if ($Progress.token) { $Progress.token } else { $Token })" }; UseBasicParsing = $true; TimeoutSec = 60 }
        if ($body) { $call.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 12)); $call.ContentType = 'application/json' }
        try { Invoke-RestMethod @call }
        catch {
            $status = [int]$_.Exception.Response.StatusCode
            $detail = "$($_.ErrorDetails.Message)"
            try { $detail = ($detail | ConvertFrom-Json).error.message } catch {}
            if (-not $detail) { $detail = $_.Exception.Message }
            throw "Azure ($status): $detail"
        }
    }
    $root = "/subscriptions/$($Config.subscription)/resourceGroups/$($Config.resourceGroup)/providers/Microsoft.HybridCompute/machines"
    function Get-Extensions($machine) { @((Arm 'GET' "$root/$machine/extensions?$api").value) }
    function Find-Extension($machine, $publisher, $type) { @(Get-Extensions $machine | Where-Object { $_.properties.publisher -eq $publisher -and $_.properties.type -eq $type })[0] }
    function Get-Kind($publisher, $type) {
        if ($type -eq 'LcmController') { 'core' } elseif ($publisher -match '^Microsoft\.(AzureStack|Edge)(\.|$)') { 'platform' } else { 'user' }
    }

    if ($Action -eq 'list') {
        $machines = @(); $map = [ordered]@{}; $location = $Config.location
        foreach ($name in @($Config.machines)) {
            Say "$name の Extension を取得しています"
            try {
                $machine = Arm 'GET' "$root/${name}?$api"
                if (-not $location) { $location = "$($machine.location)" }
                $items = Get-Extensions $name
                $machines += [pscustomobject]@{ name = $name; status = "$($machine.properties.status)"; agent = "$($machine.properties.agentVersion)"; error = '' }
                foreach ($item in $items) {
                    $p = $item.properties; $key = "$($p.publisher)/$($p.type)"
                    if (-not $map.Contains($key)) { $map[$key] = [pscustomobject]@{ key = $key; name = "$($item.name)"; publisher = "$($p.publisher)"; type = "$($p.type)"; kind = (Get-Kind $p.publisher $p.type); latest = ''; nodes = @() } }
                    $text = "$($p.instanceView.status.message)" -replace '\s+', ' '
                    if ($p.provisioningState -ne 'Failed') { $text = '' } elseif ($text.Length -gt 6000) { $text = $text.Substring(0, 4000) + ' … ' + $text.Substring($text.Length - 2000) }
                    $map[$key].nodes += [pscustomobject]@{ machine = $name; version = "$($p.typeHandlerVersion)"; state = "$($p.provisioningState)"; message = $text; auto = [bool]$p.enableAutomaticUpgrade }
                }
            } catch { $machines += [pscustomobject]@{ name = $name; status = ''; agent = ''; error = $_.Exception.Message } }
        }
        if (-not @($machines | Where-Object { -not $_.error })) { throw ($machines | ForEach-Object { "$($_.name): $($_.error)" }) -join ' / ' }
        foreach ($entry in @($map.Values)) {
            Say "$($entry.name) の公開バージョンを確認しています"
            try {
                $versions = @((Arm 'GET' "/subscriptions/$($Config.subscription)/providers/Microsoft.HybridCompute/locations/$location/publishers/$($entry.publisher)/extensionTypes/$($entry.type)/versions?$api").value | ForEach-Object { "$($_.properties.version)" })
                $entry.latest = "$(@($versions | Where-Object { $_ -match '^\d+(\.\d+){1,3}$' } | Sort-Object { [version]$_ })[-1])"
            } catch {}
        }
        # For failed extensions, look inside the node (read only) to tell a real fault from a stale report.
        $probe = {
            param($publisher, $type, $version, $names)
            $full = "$publisher.$type"
            $agent = ''; try { $agent = "$((& "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe" show -j | Out-String | ConvertFrom-Json).status)" } catch {}
            $services = @(foreach ($n in $names) { [pscustomobject]@{ name = $n; status = "$((Get-Service $n -ErrorAction SilentlyContinue).Status)" } })
            $file = Get-ChildItem "C:\Packages\Plugins\$full\$version\status\*.status" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
            $report = ''; $reported = ''
            if ($file) { try { $report = "$((Get-Content $file.FullName -Raw | ConvertFrom-Json)[0].status.status)"; $reported = $file.LastWriteTimeUtc.ToString('o') } catch {} }
            # how long the last enable run started by Azure Arc took, and whether it was accepted
            $run = $null; $start = $null
            $pattern = '^\[([\d\- :.]+)\].*?(Executing Enable command|Enable command) for extension: ' + [regex]::Escape($full) + ' with version'
            foreach ($line in @(Get-ChildItem C:\ProgramData\GuestConfig\ext_mgr_logs\gc_ext*.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 3 | Select-String -Pattern $pattern)) {
                $at = [datetime]::Parse($line.Matches[0].Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
                if ($line.Matches[0].Groups[2].Value -eq 'Executing Enable command') { $start = $at }
                elseif ($start) { $run = [pscustomobject]@{ endUtc = $at.ToUniversalTime().ToString('o'); seconds = [int]($at - $start).TotalSeconds; ok = $line.Line -match 'completed successfully' }; $start = $null }
            }
            # an agent log that is no longer written, or records from before this installation, say nothing about now
            $log = Get-Item C:\ProgramData\GuestConfig\ext_mgr_logs\gc_ext.log -ErrorAction SilentlyContinue
            $folder = Get-Item "C:\Packages\Plugins\$full\$version" -ErrorAction SilentlyContinue
            [pscustomobject]@{ agent = $agent; services = $services; report = $report; reportedUtc = $reported; run = $run; error = ''
                checkedUtc = [datetime]::UtcNow.ToString('o'); logUtc = $(if ($log) { $log.LastWriteTimeUtc.ToString('o') } else { '' }); installedUtc = $(if ($folder) { $folder.CreationTimeUtc.ToString('o') } else { '' }) }
        }
        $guideRoot = Split-Path $BackupDir; if (-not (Test-Path -LiteralPath (Join-Path $guideRoot 'error-guide.json'))) { $guideRoot = Split-Path (Split-Path $guideRoot) }
        $guide = $null; try { $guide = Get-Content -LiteralPath (Join-Path $guideRoot 'error-guide.json') -Raw -Encoding UTF8 | ConvertFrom-Json } catch {}
        foreach ($entry in @($map.Values)) {
            $names = @($guide.baseServices); if (-not $names) { $names = @('himds', 'GCArcService', 'ExtensionService') }
            $names = @($names) + @($guide.extensionServices.($entry.type) | Where-Object { $_ })
            foreach ($item in @($entry.nodes | Where-Object state -eq 'Failed')) {
                Say "$($item.machine) の中の状態を確認しています"
                $session = $null
                try {
                    $target = @($Nodes | Where-Object { ($_ -split '\.')[0] -eq $item.machine })[0]; if (-not $target) { $target = $item.machine }
                    $open = @{ ComputerName = $target }; if ($Credential) { $open.Credential = $Credential }
                    if ($TestArm) { throw 'テスト実行のため、ノードには接続しません' }
                    $session = New-PSSession @open -ErrorAction Stop
                    $local = Invoke-Command -Session $session -ScriptBlock $probe -ArgumentList $entry.publisher, $entry.type, $item.version, $names | Select-Object agent, services, report, reportedUtc, run, checkedUtc, logUtc, installedUtc, error
                } catch { $local = [pscustomobject]@{ error = $_.Exception.Message } }
                finally { if ($session) { Remove-PSSession $session -ErrorAction SilentlyContinue } }
                $item | Add-Member -NotePropertyName local -NotePropertyValue $local -Force
            }
        }

        # The Azure portal shows the cluster-level view, which is kept separately from the per-node resources.
        Say 'クラスター単位の Extension を取得しています'
        $cluster = [pscustomobject]@{ name = ''; error = ''; extensions = @() }
        try {
            $all = @((Arm 'GET' "/subscriptions/$($Config.subscription)/resourceGroups/$($Config.resourceGroup)/providers/Microsoft.AzureStackHCI/clusters?api-version=2024-04-01").value)
            $mine = @($all | Where-Object { @($_.properties.reportedProperties.nodes | Where-Object { @($Config.machines) -contains $_.name }).Count })
            if (-not $mine -and $all.Count -eq 1) { $mine = $all }
            if (-not $mine) { throw 'このノードを含むクラスターが見つかりません' }
            $cluster.name = "$($mine[0].name)"
            $cluster.extensions = @(foreach ($item in @((Arm 'GET' "$($mine[0].id)/arcSettings/default/extensions?api-version=2024-04-01").value)) {
                $p = $item.properties; $q = $p.extensionParameters
                [pscustomobject]@{ key = "$($q.publisher)/$($q.type)"; name = "$($item.name)"; want = "$($q.typeHandlerVersion)"; state = "$($p.aggregateState)"
                    nodes = @(foreach ($n in @($p.perNodeExtensionDetails)) { [pscustomobject]@{ machine = "$($n.name)"; version = "$($n.typeHandlerVersion)"; state = "$($n.state)" } }) }
            })
        } catch { $cluster.error = $_.Exception.Message }
        Say '取得しました'
        return [pscustomobject]@{ atUtc = [datetime]::UtcNow.ToString('o'); location = $location; machines = $machines; extensions = @($map.Values); cluster = $cluster }
    }

    # ---- changes: one node at a time, stop at the first failure ----
    function Wait-Extension($machine, $publisher, $type, $version, $before) {
        $deadline = (Get-Date).AddMinutes(30)
        $started = Get-Date; $ran = $false
        # an error that was already there before the request does not tell anything about this request
        $old = "$($before.properties.instanceView.status.message)"
        while ($true) {
            Start-Sleep -Seconds $(if ($TestArm) { 1 } else { 20 })
            $now = Find-Extension $machine $publisher $type
            $state = "$($now.properties.provisioningState)"
            $arrived = -not $version -or "$($now.properties.typeHandlerVersion)" -eq $version
            if ($state -eq 'Succeeded' -and $arrived) { return }
            # right after the request the old state is still shown for a while
            if ($state -match '^(Creating|Updating|Deleting)$') { $ran = $true }
            $fresh = $ran -or -not $before -or "$($before.properties.provisioningState)" -ne 'Failed' -or "$($now.properties.instanceView.status.message)" -ne $old
            if ($state -eq 'Failed' -and $fresh -and ($arrived -or ((Get-Date) - $started).TotalMinutes -gt 5)) { throw "$machine で失敗しました: $($now.properties.instanceView.status.message)" }
            if (-not $fresh -and ((Get-Date) - $started).TotalSeconds -gt $(if ($TestArm) { 5 } else { 600 })) { throw "$machine の状態が変わりませんでした。要求した操作は、ノードで実行されていない可能性があります（表示中のエラーは、操作前のものです）" }
            if ((Get-Date) -gt $deadline) { throw "$machine で 30 分以内に完了を確認できませんでした（状態: $state）。Azure ポータルで確認してください" }
            Say "$machine : $($state)（完了を待っています）"
        }
    }
    $publisher = "$($Request.publisher)"; $type = "$($Request.type)"; $version = "$($Request.version)"
    $kind = Get-Kind $publisher $type
    if ($Action -eq 'reinstall') {
        if ($kind -eq 'core') { throw '更新の実行役（LcmController）は、アンインストールできません' }
        if ($kind -ne 'user' -and -not $Request.unsupported) { throw '必須の Extension の再インストールは非サポートです。画面で確認にチェックしてから実行してください' }
    }
    $done = @()
    foreach ($machine in @($Request.machines)) {
        if (@($Config.machines) -notcontains $machine) { throw "対象外のノードです: $machine" }
        $current = Find-Extension $machine $publisher $type
        if ($current -and "$($current.properties.provisioningState)" -match '^(Creating|Updating|Deleting)$') { throw "$machine の $type は処理中です（$($current.properties.provisioningState)）。終わってから実行してください" }
        if ($Action -eq 'reapply') {
            if (-not $current) { throw "$machine に $type はありません" }
            Say "$machine : 同じ版の再適用を要求します"
            [void](Arm 'PATCH' "$root/$machine/extensions/$($current.name)?$api" @{ properties = @{ forceUpdateTag = [datetime]::UtcNow.ToString('yyyyMMddHHmmss') } })
            Start-Sleep -Seconds $(if ($TestArm) { 0 } else { 30 })
            Wait-Extension $machine $publisher $type '' $current
        }
        elseif ($Action -in 'reinstall', 'install') {
            if ($Action -eq 'install' -and $current) { throw "$machine には $type があります" }
            $model = $current
            if (-not $model) { foreach ($other in @($Config.machines)) { if (-not $model) { $model = Find-Extension $other $publisher $type } } }
            if (-not $model) { throw "$type の設定を参照できるノードがありません" }
            $host_ = Arm 'GET' "$root/${machine}?$api"
            New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $BackupDir "$machine-$type-$(Get-Date -Format yyyyMMdd-HHmmss).json") -Value (ConvertTo-Json -InputObject $model -Depth 12) -Encoding UTF8
            $p = $model.properties
            $properties = @{ publisher = $publisher; type = $type; typeHandlerVersion = $(if ($version) { $version } else { "$($p.typeHandlerVersion)" })
                autoUpgradeMinorVersion = [bool]$p.autoUpgradeMinorVersion; enableAutomaticUpgrade = [bool]$p.enableAutomaticUpgrade }
            if ($p.settings) { $properties.settings = $p.settings }
            $path = "$root/$machine/extensions/$($model.name)?$api"
            if ($current) {
                Say "$machine : アンインストールしています"
                [void](Arm 'DELETE' $path)
                $deadline = (Get-Date).AddMinutes(20)
                while (Find-Extension $machine $publisher $type) {
                    if ((Get-Date) -gt $deadline) { throw "$machine のアンインストールが 20 分以内に終わりませんでした" }
                    Start-Sleep -Seconds $(if ($TestArm) { 1 } else { 20 })
                    Say "$machine : アンインストールの完了を待っています"
                }
            }
            Say "$machine : インストールしています"
            [void](Arm 'PUT' $path @{ location = "$($host_.location)"; properties = $properties })
            Wait-Extension $machine $publisher $type $properties.typeHandlerVersion
        }
        else { throw "Unknown action: $Action" }
        Say "$machine : 完了しました"
        $done += $machine
    }
    return [pscustomobject]@{ done = $done }
}

$azure = @{ config = $null; token = $null; login = $null; error = $null; inventory = $null; job = $null; handle = $null; action = ''; request = $null; last = $null; started = $null; lastList = [datetime]::MinValue; progress = $null; revision = 0 }
$azurePath = Join-Path $PSScriptRoot 'azure.json'
$extensionBackup = Join-Path $PSScriptRoot 'extension-backup'

# Called again when the tool switches to another cluster.
function Reset-Azure {
    if ($azure.job) { [void]$azure.job.BeginStop($null, $null); $azure.job = $null }
    $azure.config = $null; $azure.inventory = $null; $azure.error = $null; $azure.last = $null; $azure.progress = $null; $azure.lastList = [datetime]::MinValue; $azure.revision++
    if (Test-Path -LiteralPath $azurePath) { try { $azure.config = Get-Content -LiteralPath $azurePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
}
Reset-Azure
if ($TestArmScript) { $azure.token = @{ access = 'test'; refresh = ''; expires = [datetime]::MaxValue; tenant = 'test'; user = 'test' } }

function Save-AzureConfig($Config) {
    $azure.config = $Config
    Set-Content -LiteralPath $azurePath -Encoding UTF8 -Value (ConvertTo-Json -InputObject $Config -Depth 4)
}

function Invoke-TokenRequest($Tenant, $Body) {
    try { Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$Tenant/oauth2/v2.0/token" -Body $Body -UseBasicParsing -TimeoutSec 30 }
    catch {
        $detail = "$($_.ErrorDetails.Message)"
        try { $json = $detail | ConvertFrom-Json; if ($json.error -eq 'authorization_pending' -or $json.error -eq 'slow_down') { return $null }; $detail = ($json.error_description -split "`r?`n")[0] } catch {}
        if (-not $detail) { $detail = $_.Exception.Message }
        throw $detail
    }
}

function Set-Token($Response, $Tenant) {
    $user = ''
    try {
        $part = "$($Response.id_token)".Split('.')[1].Replace('-', '+').Replace('_', '/'); $part = $part.PadRight($part.Length + (4 - $part.Length % 4) % 4, '=')
        $user = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($part)) | ConvertFrom-Json).preferred_username
    } catch {}
    if (-not $user -and $azure.token) { $user = $azure.token.user }
    $azure.token = @{ access = $Response.access_token; refresh = $Response.refresh_token; expires = [datetime]::UtcNow.AddSeconds([int]$Response.expires_in); tenant = $Tenant; user = "$user" }
    $azure.error = $null; $azure.login = $null; $azure.revision++
}

function Get-AccessToken {
    if (-not $azure.token) { return $null }
    if ($azure.token.expires -lt [datetime]::UtcNow.AddMinutes(40)) {
        try { Set-Token (Invoke-TokenRequest $azure.token.tenant @{ client_id = $azureClientId; grant_type = 'refresh_token'; refresh_token = $azure.token.refresh; scope = $azureScope }) $azure.token.tenant }
        catch { $azure.token = $null; $azure.error = "サインインの有効期限が切れました。もう一度サインインしてください。($($_.Exception.Message))"; $azure.revision++; return $null }
    }
    return $azure.token.access
}

function ConvertTo-Base64Url([byte[]] $Bytes) { [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
function Get-RandomText { $bytes = New-Object byte[] 32; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes); ConvertTo-Base64Url $bytes }

function Start-AzureJob($Action, $Request) {
    if ($azure.job) { return $false }
    if ($Action -ne 'discover') {
        if (-not $azure.config -or -not $azure.config.subscription) { $azure.error = 'Azure の接続先が未設定です。接続設定で「ノードから自動取得」を押してください'; $azure.revision++; return $false }
        if (-not $TestArm -and -not (Get-AccessToken)) { if (-not $azure.error) { $azure.error = 'Azure にサインインしていません'; $azure.revision++ }; return $false }
    }
    $azure.action = $Action; $azure.request = $Request; $azure.error = $null; $azure.started = [datetime]::UtcNow
    $azure.progress = [hashtable]::Synchronized(@{ message = ''; log = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList)) })
    $token = if ($azure.token) { $azure.token.access } else { '' }
    $azure.job = [powershell]::Create().AddScript($extensionWorker.ToString()).AddArgument($Action).AddArgument($azure.config).AddArgument($token).AddArgument($Nodes).AddArgument($Credential).AddArgument($Request).AddArgument($azure.progress).AddArgument($TestArmScript).AddArgument($extensionBackup)
    $azure.progress.token = $token
    $azure.handle = $azure.job.BeginInvoke()
    $azure.revision++
    return $true
}

function Test-ClusterUpdating {
    if ($pre.job -or $tasks.update.job) { return $true }
    if (@($tasks.run.result.updates | Where-Object { "$($_.state)" -match '^(Installing|Preparing|Downloading|HealthChecking)$' })) { return $true }
    if ($state.json) { try { if ("$((ConvertFrom-Json $state.json).environment.state)" -match 'UpdateInProgress|PreparationInProgress') { return $true } } catch {} }
    return $false
}

function Start-AzureRequest($Body) {
    $action = "$($Body.action)"
    $azure.error = $null
    if ($action -eq 'discover') { if (-not @($Nodes).Count) { $azure.error = '先にクラスターの接続設定を行ってください'; $azure.revision++; return $false }; if ($conn.needPassword) { $azure.error = '先にクラスターの接続設定でパスワードを入力してください'; $azure.revision++; return $false }; return (Start-AzureJob 'discover' $null) }
    if ($action -eq 'save') {
        foreach ($field in 'tenant', 'subscription') { if ("$($Body.$field)" -notmatch '^[0-9a-fA-F-]{36}$') { $azure.error = 'テナント ID とサブスクリプション ID は GUID の形式で入力してください'; $azure.revision++; return $false } }
        if ("$($Body.resourceGroup)" -notmatch '^[\w\.\-\(\)]{1,90}$') { $azure.error = 'リソース グループ名を確認してください'; $azure.revision++; return $false }
        $machines = @("$($Body.machines)" -split '[,;\s]+' | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]*$' })
        if (-not $machines) { $machines = @($Nodes | ForEach-Object { ($_ -split '\.')[0] }) }
        Save-AzureConfig ([pscustomobject]@{ tenant = "$($Body.tenant)"; subscription = "$($Body.subscription)"; resourceGroup = "$($Body.resourceGroup)"; location = ''; machines = $machines })
        $azure.inventory = $null; $azure.lastList = [datetime]::MinValue; $azure.revision++
        return $true
    }
    if ($action -eq 'signout') { $azure.token = $null; $azure.login = $null; $azure.inventory = $null; $azure.revision++; return $true }
    if ($action -in 'signin-browser', 'signin-device') {
        $tenant = if ($azure.config -and $azure.config.tenant) { "$($azure.config.tenant)" } else { 'organizations' }
        try {
            if ($action -eq 'signin-device') {
                $code = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$tenant/oauth2/v2.0/devicecode" -Body @{ client_id = $azureClientId; scope = $azureScope } -UseBasicParsing -TimeoutSec 30
                $azure.login = @{ mode = 'device'; tenant = $tenant; code = $code.device_code; userCode = "$($code.user_code)"; url = "$($code.verification_uri)"; interval = [int]$code.interval; next = [datetime]::UtcNow; expires = [datetime]::UtcNow.AddSeconds([int]$code.expires_in) }
            } else {
                $verifier = Get-RandomText; $stateText = Get-RandomText
                $challenge = ConvertTo-Base64Url ([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($verifier)))
                $redirect = "http://localhost:$Port"
                $url = "https://login.microsoftonline.com/$tenant/oauth2/v2.0/authorize?client_id=$azureClientId&response_type=code&redirect_uri=$([uri]::EscapeDataString($redirect))&scope=$([uri]::EscapeDataString($azureScope))&state=$stateText&code_challenge=$challenge&code_challenge_method=S256&prompt=select_account"
                $azure.login = @{ mode = 'browser'; tenant = $tenant; verifier = $verifier; state = $stateText; redirect = $redirect; url = $url; userCode = ''; expires = [datetime]::UtcNow.AddMinutes(10) }
            }
        } catch { $azure.error = "サインインを開始できませんでした: $($_.Exception.Message)" }
        $azure.revision++
        return [bool]$azure.login
    }
    if ($action -eq 'refresh') { return (Start-AzureJob 'list' $null) }
    if ($action -in 'reapply', 'reinstall', 'install') {
        if (Test-ClusterUpdating) { $azure.error = 'クラスターの更新やチェックの実行中は、Extension を変更できません'; $azure.revision++; return $false }
        if ("$($Body.publisher)" -notmatch '^[\w.-]+$' -or "$($Body.type)" -notmatch '^[\w.-]+$' -or "$($Body.version)" -notmatch '^(\d+(\.\d+){1,3})?$' -or -not @($Body.machines)) { $azure.error = '指定が正しくありません'; $azure.revision++; return $false }
        return (Start-AzureJob $action ([pscustomobject]@{ publisher = "$($Body.publisher)"; type = "$($Body.type)"; version = "$($Body.version)"; machines = @($Body.machines); unsupported = ($Body.unsupported -eq $true) }))
    }
    return $false
}

function Complete-AzureLogin($Query) {
    $login = $azure.login
    if (-not $login -or $login.mode -ne 'browser' -or $Query['state'] -ne $login.state) { return }
    try {
        if ($Query['error']) { throw "$($Query['error']): $(($Query['error_description'] -split "`r?`n")[0])" }
        Set-Token (Invoke-TokenRequest $login.tenant @{ client_id = $azureClientId; grant_type = 'authorization_code'; code = $Query['code']; redirect_uri = $login.redirect; code_verifier = $login.verifier; scope = $azureScope }) $login.tenant
        Write-Log 'Azure sign-in completed.'
        [void](Start-AzureJob 'list' $null)
    } catch { $azure.login = $null; $azure.error = "サインインできませんでした: $($_.Exception.Message)"; $azure.revision++ }
}

function Complete-Azure {
    $login = $azure.login
    if ($login -and $login.expires -lt [datetime]::UtcNow) { $azure.login = $null; $azure.error = 'サインインの待ち時間を過ぎました。もう一度実行してください'; $azure.revision++; $login = $null }
    if ($login -and $login.mode -eq 'device' -and $login.next -le [datetime]::UtcNow) {
        $login.next = [datetime]::UtcNow.AddSeconds([Math]::Max(5, $login.interval))
        try {
            $response = Invoke-TokenRequest $login.tenant @{ client_id = $azureClientId; grant_type = 'urn:ietf:params:oauth:grant-type:device_code'; device_code = $login.code }
            if ($response) { Set-Token $response $login.tenant; Write-Log 'Azure sign-in completed.'; [void](Start-AzureJob 'list' $null) }
        } catch { $azure.login = $null; $azure.error = "サインインできませんでした: $($_.Exception.Message)"; $azure.revision++ }
    }
    # with many nodes a change can outlast one token, so the running job is handed a fresh one
    if ($azure.job -and $azure.token -and -not $TestArmScript -and (Get-AccessToken)) { $azure.progress.token = $azure.token.access }
    if ($azure.job -and $azure.handle.IsCompleted) {
        $action = $azure.action
        try {
            $output = @($azure.job.EndInvoke($azure.handle))
            if (-not $output.Count) { throw '結果がありません' }
            if ($action -eq 'discover') { Save-AzureConfig $output[-1] }
            elseif ($action -eq 'list') { $azure.inventory = $output[-1]; $azure.lastList = [datetime]::UtcNow }
            else {
                $azure.last = [pscustomobject]@{ action = $action; type = $azure.request.type; ok = $true; detail = "完了: $($output[-1].done -join ', ')"; atUtc = [datetime]::UtcNow.ToString('o'); log = @($azure.progress.log) }
            }
        } catch {
            $message = $_.Exception.GetBaseException().Message
            if ($action -in 'discover', 'list') { $azure.error = $message; if ($action -eq 'list') { $azure.lastList = [datetime]::UtcNow } }
            else { $azure.last = [pscustomobject]@{ action = $action; type = $azure.request.type; ok = $false; detail = $message; atUtc = [datetime]::UtcNow.ToString('o'); log = @($azure.progress.log) } }
        } finally {
            $azure.job.Dispose(); $azure.job = $null; $azure.revision++
            if ($action -notin 'discover', 'list') {
                Add-Record ([pscustomobject]@{ type = 'extension'; atUtc = [datetime]::UtcNow.ToString('o'); id = $action; what = "$($azure.request.type) $($azure.request.version) $($azure.request.machines -join ',')"; ok = $azure.last.ok; detail = $azure.last.detail })
                [void](Start-AzureJob 'list' $null)
            }
        }
    }
    # keep the health summary current while signed in
    if (-not $azure.job -and $azure.token -and $azure.config -and ([datetime]::UtcNow - $azure.lastList).TotalMinutes -ge 10) { $azure.lastList = [datetime]::UtcNow; [void](Start-AzureJob 'list' $null) }
}

function Get-AzureState {
    [ordered]@{
        config = $azure.config; revision = $azure.revision; error = $azure.error
        signedIn = [bool]$azure.token; user = "$($azure.token.user)"
        login = if ($azure.login) { [ordered]@{ mode = $azure.login.mode; url = $azure.login.url; userCode = $azure.login.userCode } } else { $null }
        busy = if ($azure.job) { $azure.action } else { '' }
        target = if ($azure.job -and $azure.request) { "$($azure.request.type)" } else { '' }
        targets = if ($azure.job -and $azure.request) { @($(if ($azure.request.items) { $azure.request.items } else { $azure.request }) | ForEach-Object { [ordered]@{ type = "$($_.type)"; machines = @($_.machines) } }) } else { @() }
        startedUtc = if ($azure.job -and $azure.started) { $azure.started.ToString('o') } else { '' }
        message = "$($azure.progress.message)"
        log = if ($azure.job -and $azure.action -notin 'discover', 'list') { @($azure.progress.log) } else { @() }
        last = $azure.last
        inventory = $azure.inventory
    }
}
