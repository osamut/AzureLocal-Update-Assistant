# Read-only individual checks (probe names start with "x-"), executed on every node.
# ok = passed, unknown = no automatic verdict (the current values are only shown).
$moreProbeScript = {
    param($Probe, $Titles)
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    function Row($ok, $detail, $unknown = $false, $value = '') { [pscustomobject]@{ node = $env:COMPUTERNAME; ok = [bool]$ok; detail = "$detail"; total = 0; free = 0; unknown = [bool]$unknown; value = "$value"; warn = $false } }
    function Show($detail, $value = '') { Row $false $detail $true $value }
    function Judge($bad, $good) { $bad = @($bad | Where-Object { $_ }); if ($bad.Count) { Row $false ($bad -join ' / ') } else { Row $true $good } }
    function Same($value) { Row $true $value $false $value }   # verdict is made by comparing the nodes
    function Cau { try { Get-CauClusterRole } catch { if ("$($_.Exception.Message)" -notmatch 'not configured') { throw } } }
    function Cim($class) { Get-CimInstance -ClassName $class }
    function Physical { @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' } | Sort-Object Name) }
    function Modules($names) { (@(Get-Module -ListAvailable -Name $names | Sort-Object Name, Version -Descending | ForEach-Object { "$($_.Name) $($_.Version)" }) | Select-Object -Unique) -join ', ' }
    function Reg($path, $name) { (Get-ItemProperty -Path $path -ErrorAction SilentlyContinue).$name }
    try {
        switch ($Probe) {
            'x-fault' {
                $faults = @(Get-HealthFault)
                foreach ($title in @($Titles | Sort-Object -Unique)) {
                    if ($title -notmatch '^Microsoft\.Health\.FaultType\.') { Show "この項目を自動で判定する方法がありません: $title"; continue }
                    $hit = @($faults | Where-Object { "$($_.FaultType)" -eq $title })
                    $now = ''
                    if ($title -match 'CpuUsage') { $now = ' / 現在の CPU 使用率 ' + (Cim Win32_Processor | Measure-Object LoadPercentage -Average).Average + '%' }
                    if ($title -match 'PoolCapacity') { $now = ' / ' + ((Get-StoragePool -IsPrimordial $false | ForEach-Object { '{0} 割り当て {1:P0}' -f $_.FriendlyName, ($_.AllocatedSize / $_.Size) }) -join ', ') }
                    if ($hit) {
                        $row = Row $false ("この障害通知は出たままです: " + (($hit | ForEach-Object { "$($_.Reason)" }) -join ' / ') + $now)
                        if ($title -match 'PoolCapacity') {
                            $used = (Get-StoragePool -IsPrimordial $false | ForEach-Object { $_.AllocatedSize / $_.Size } | Measure-Object -Maximum).Maximum
                            if ($null -ne $used -and $used -le 0.80) { $row.warn = $true; $row.detail += '（80% 以下のため、理解した上で OK にできます）' }
                            elseif ($null -ne $used) { $row.detail += '（80% を超えているため、OK にはできません）' }
                        }
                        $row
                    }
                    else { Row $true "この障害通知は、今は出ていません: $title$now" }
                }
            }
            'x-svcaccount' { $s = @(Get-CimInstance Win32_Service -Filter "Name='ECEAgent' OR Name='HciCloudManagementSvc' OR Name LIKE '%Orchestrator%'"); if (-not $s) { Show '対象のサービスが見つかりません' } else { Judge ($s | Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' } | ForEach-Object { "$($_.Name) $($_.State)（$($_.StartName)）" }) ('サービスは起動中: ' + (($s | ForEach-Object { "$($_.Name)（$($_.StartName)）" }) -join ', ')) } }
            'x-adminop' { Judge (Get-ActionPlanInstances | Where-Object { "$($_.ActionPlanName)" -match 'AddNode|RepairNode|Add.?Server|Repair.?Server|ScaleOut' -and "$($_.Status)" -notmatch '^(Completed|Succeeded)$' } | ForEach-Object { "$($_.ActionPlanName) $($_.Status)" }) 'ノードの追加・修復で未完了の操作はありません' }
            'x-ipfree' { Show ('クラスターで使用中の IP: ' + ((Get-ClusterResource | Where-Object { "$($_.ResourceType)" -eq 'IP Address' } | ForEach-Object { "$($_.Name)=" + ($_ | Get-ClusterParameter -Name Address).Value }) -join ', ') + '。インフラ用の範囲の空き数は自動で判定できません') }
            'x-moc' { $s = @(Get-Service wssdagent, wssdcloudagent -ErrorAction SilentlyContinue); $g = @(Get-ClusterGroup | Where-Object { $_.Name -match '^ca-' }); Judge (@($s | Where-Object { $_.Name -eq 'wssdagent' -and "$($_.Status)" -ne 'Running' } | ForEach-Object { "$($_.Name) $($_.Status)" }) + @($g | Where-Object { "$($_.State)" -ne 'Online' } | ForEach-Object { "クラウド エージェントの役割 $($_.State)" }) + @(if (-not $s) { 'MOC のサービスがありません' })) 'MOC のエージェントと役割は稼働中（公式の事前確認と同じ内容ではありません）' }
            'x-aks' { $m = Modules AksHci; if ($m) { Row $false "旧版の AKS モジュールがあります: $m" } else { Row $true '旧版の AKS (AksHci) は入っていません' } }
            'x-vm' { $vms = @(Get-VM); Judge ($vms | ForEach-Object { $why = @(); if (Get-VMAssignableDevice -VM $_) { $why += '専有デバイス' }; if ($_ | Get-VMHardDiskDrive | Where-Object { $_.Path -and $_.Path -notlike "$env:SystemDrive\ClusterStorage\*" }) { $why += 'ローカル ディスク' }; if ($why) { "$($_.Name): $($why -join '・')" } }) "このノードの VM $($vms.Count) 台に、移動できない構成はありません" }
            'x-onenode' { $n = @(Get-ClusterNode).Count; Row ($n -gt 1) "クラスターは $n ノード構成" }
            'x-os' { $os = Cim Win32_OperatingSystem; Row ([version]$os.Version -ge [version]'6.2') "$($os.Caption) $($os.Version)" }
            'x-dotnet' { $rel = [int](Reg 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' 'Release'); Row ($rel -ge 378389 -and $PSVersionTable.PSVersion.Major -ge 5) ".NET Framework リリース $rel、PowerShell $($PSVersionTable.PSVersion)" }
            'x-remoting' { $null = Test-WSMan -ComputerName localhost; $null = Cim Win32_ComputerSystem; $s = Get-Service WinRM; Row ("$($s.Status)" -eq 'Running') "WinRM $($s.Status)。このツールからのリモート接続と WMI 参照に成功" }
            'x-shutdownfw' { $r = @(Get-NetFirewallRule -Name 'Wininit-Shutdown-In-Rule*'); Judge (@($r | Where-Object { "$($_.Enabled)" -ne 'True' -or "$($_.Action)" -ne 'Allow' } | ForEach-Object { "$($_.DisplayName) が無効" }) + @(if (-not $r) { '規則がありません' })) 'リモート シャットダウンの許可規則は有効' }
            'x-caurole' { if (Cau) { Row $true '自動更新の役割は追加されています' } else { Row $false '自動更新の役割は追加されていません' } }
            'x-caurole-on' { $r = @(Cau); if (-not $r) { Row $false '自動更新の役割は追加されていません' } else { $v = @($r | Where-Object { "$($_.Name)" -match 'Status|Enabled' } | ForEach-Object { "$($_.Value)" }); Row (($v -join ' ') -match 'Online|True') ('役割の状態: ' + ($v -join ', ')) } }
            'x-owners' { $up = @(Get-ClusterNode | Where-Object { "$($_.State)" -eq 'Up' }); Row ($up.Count -ge 2) "所有者になれる稼働中のノード $($up.Count) 台" }
            'x-cauplugin' { $p = @(Get-CauPlugin); Row ($p.Count -gt 0) ('登録されている部品: ' + (($p | ForEach-Object { "$($_.Name)" }) -join ', ')) }
            'x-cauplugin-same' { Same ('登録されている部品: ' + ((Get-CauPlugin | Sort-Object Name | ForEach-Object { "$($_.Name)" }) -join ', ')) }
            'x-cauoptions' { $r = @(Cau); if (-not $r) { Row $true '自動更新の役割がないため、保存された設定値はありません' } else { Show (($r | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', ') } }
            'x-cauwarn' { $r = @(Cau); $w = ($r | Where-Object { $_.Name -eq 'WarnAfter' }).Value; $s = ($r | Where-Object { $_.Name -eq 'StopAfter' }).Value; if ($w -and $s) { Row ([timespan]"$w" -lt [timespan]"$s") "WarnAfter $w / StopAfter $s" } else { Row $true '時間の設定がないため対象外' } }
            'x-causcript' { $r = @(Cau | Where-Object { $_.Name -match '^(Pre|Post)UpdateScript$' -and $_.Value }); if (-not $r) { Row $true '前後処理スクリプトは使っていません' } else { Judge ($r | Where-Object { -not (Test-Path -LiteralPath "$($_.Value)") } | ForEach-Object { "$($_.Value) を読めません" }) 'スクリプトを読めます' } }
            'x-causcript-same' { $r = @(Cau | Where-Object { $_.Name -match '^(Pre|Post)UpdateScript$' -and $_.Value }); Same $(if (-not $r) { '前後処理スクリプトは使っていません' } else { ($r | ForEach-Object { "$($_.Name) " + (Get-FileHash -LiteralPath "$($_.Value)").Hash }) -join ', ' }) }
            'x-autoupdate' { $k = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'; $off = Reg $k 'NoAutoUpdate'; $opt = Reg $k 'AUOptions'; Row ($off -eq 1 -or $opt -ne 4) "NoAutoUpdate=$off AUOptions=$opt（4 は自動インストール）" }
            'x-wusource' { $w = Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate' 'WUServer'; Same ('更新の取得元: ' + $(if ($w) { $w } else { 'Microsoft Update（既定）' })) }
            'x-ssl' {
                foreach ($name in 'login.microsoftonline.com', 'management.azure.com') {
                    $client = New-Object Net.Sockets.TcpClient
                    try {
                        $client.Connect($name, 443)
                        $ssl = New-Object Net.Security.SslStream($client.GetStream()); $ssl.AuthenticateAsClient($name, $null, [Security.Authentication.SslProtocols]::Tls12, $false)
                        $issuer = $ssl.RemoteCertificate.Issuer
                        Row ($issuer -match 'Microsoft|DigiCert') "${name} の証明書の発行元: $issuer"
                    } finally { $client.Close() }
                }
            }
            'x-lcm' { $s = @(Get-CimInstance Win32_Service | Where-Object { $_.StartName -match '\\' -and $_.Name -match 'ECE|Lcm|Hci' }); Show ('パスワードの一致は自動で確認できません。ドメイン アカウントで動くサービス: ' + (($s | ForEach-Object { "$($_.Name) $($_.State)（$($_.StartName)）" }) -join ', ')) }
            'x-credssp' { $v = Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CredentialsDelegation' 'AllowFreshCredentials'; Show "CredSSP クライアントのポリシー AllowFreshCredentials=$v（必要な委任の可否は公式チェックで判定します）" }
            'x-mgmtintent' { $m = @(Get-NetIntent | Where-Object { $_.IsManagementIntentSet }); Row ($m.Count -eq 1) "管理用インテント $($m.Count) 個: $(($m | ForEach-Object { $_.IntentName }) -join ', ')" }
            'x-intentstatus' { $all = @(Get-NetIntentStatus); Judge (@($all | Where-Object { "$($_.ConfigurationStatus)" -ne 'Success' } | ForEach-Object { "$($_.IntentName) $($_.Host) $($_.ConfigurationStatus)" }) + @(Get-NetAdapter -Physical | Where-Object { "$($_.Status)" -ne 'Up' } | ForEach-Object { "$($_.Name) $($_.Status)" })) "インテント $($all.Count) 件が Success、物理アダプターは Up" }
            'x-mgmtvnic' { $a = @(Get-NetAdapter -Name 'vManagement*' -ErrorAction SilentlyContinue); Judge (@($a | Where-Object { "$($_.Status)" -ne 'Up' } | ForEach-Object { "$($_.Name) $($_.Status)" }) + @(if (-not $a) { '管理用の仮想アダプターがありません' })) "$(($a | ForEach-Object Name) -join ', ') は Up" }
            'x-mgmtip' { $gw = @(Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway }); Judge (@($gw | Where-Object { $_.InterfaceAlias -notmatch '^vManagement' } | ForEach-Object { "$($_.InterfaceAlias) にゲートウェイがあります" }) + @(if (-not $gw) { 'ゲートウェイを持つアダプターがありません' })) "管理 IP は $(($gw | ForEach-Object { "$($_.InterfaceAlias) $($_.IPv4Address.IPAddress)" }) -join ', ')" }
            'x-subnet' { $all = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' }); function Net($a) { $b = ([Net.IPAddress]$a.IPAddress).GetAddressBytes(); $bits = [int]$a.PrefixLength; (0..3 | ForEach-Object { $n = [math]::Max(0, [math]::Min(8, $bits - 8 * $_)); $b[$_] -band (256 - [math]::Pow(2, 8 - $n)) }) -join '.' }; $m = @($all | Where-Object InterfaceAlias -match '^vManagement' | ForEach-Object { Net $_ }); $st = @($all | Where-Object InterfaceAlias -match 'SMB|Storage' | ForEach-Object { Net $_ }); if (-not $m) { Show '管理用アダプターの IP を特定できません' } else { Row (-not ($m | Where-Object { $st -contains $_ })) "管理 $($m -join ', ') / ストレージ $($st -join ', ')" } }
            'x-mgmtcfg' { $c = @(Get-NetIPConfiguration | Where-Object { $_.InterfaceAlias -match '^vManagement' }); if (-not $c) { Show '管理用アダプターを特定できません' } else { Row ([bool]($c[0].IPv4Address -and $c[0].IPv4DefaultGateway -and $c[0].DNSServer.ServerAddresses)) "IP $($c[0].IPv4Address.IPAddress) / GW $($c[0].IPv4DefaultGateway.NextHop) / DNS $($c[0].DNSServer.ServerAddresses -join ', ')" } }
            'x-mgmtreach' { Judge (Get-ClusterNode | Where-Object { -not (Test-Connection -ComputerName "$($_.Name)" -Count 1 -Quiet) } | ForEach-Object { "$($_.Name) へ ping が届きません" }) '全ノードの管理 IP へ ping が届きます' }
            'x-storageip' { $a = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -match 'SMB|Storage' }); Judge (@($a | Where-Object { $_.IPAddress -match '^169\.254\.' } | ForEach-Object { "$($_.InterfaceAlias) は自動割り当ての IP" }) + @(if (-not $a) { 'ストレージ用アダプターがありません' })) (($a | ForEach-Object { "$($_.InterfaceAlias) $($_.IPAddress)/$($_.PrefixLength)" }) -join ', ') }
            'x-vlan' { Same ('VLAN: ' + ((Physical | ForEach-Object { "$($_.Name)=" + (Get-NetAdapterAdvancedProperty -Name $_.Name -RegistryKeyword VlanID -ErrorAction SilentlyContinue).RegistryValue }) -join ', ')) }
            'x-nic' { Same (((Physical | ForEach-Object { "$($_.Name) $($_.LinkSpeed) $($_.InterfaceDescription -replace '\s*#\d+$', '')" }) -join ', ')) }
            'x-nicdriver' { Same (((Physical | ForEach-Object { "$($_.Name) $($_.DriverVersion)" }) -join ', ')) }
            'x-nicvendor' { $a = Physical; $virtual = (Cim Win32_ComputerSystem).Model -match 'Virtual'; if ($virtual) { Row $true '仮想環境のため対象外' } else { Judge ($a | Where-Object { $_.DriverProvider -eq 'Microsoft' } | ForEach-Object { "$($_.Name) は Windows 標準ドライバー" }) 'ベンダー製ドライバーです' } }
            'x-secureboot' { $on = try { Confirm-SecureBootUEFI } catch { $false }; $s = Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing' 'UEFICA2023Status'; if (-not $on) { Show 'セキュア ブートは無効か、確認できません' } else { Row ($s -eq 'Updated') "UEFICA2023Status=$s" } }
            'x-asr' { $m = Get-MpPreference; $i = [array]::IndexOf(@($m.AttackSurfaceReductionRules_Ids), 'd1e49aac-8f56-4280-b9ba-993a6d77406c'); $act = if ($i -ge 0) { @($m.AttackSurfaceReductionRules_Actions)[$i] } else { 0 }; Row ($act -ne 1) "PsExec / WMI の規則の動作 = $act（1 はブロック）" }
            'x-spn' { $out = @(try { setspn.exe -Q "wsman/$((Get-Cluster).Name)" 2>&1 | ForEach-Object { "$_" } } catch { "$($_.Exception.Message)" }); if ($out -match '^CN=') { Row $false ($out -join ' ') } elseif ($out -match 'No such SPN') { Row $true 'クラスター名の wsman の登録はありません' } else { Show "ノードから Active Directory を照会できません。管理端末で setspn -Q wsman/$((Get-Cluster).Name) を実行してください" } }
            'x-lldp' { Show "DCB 機能: $((Get-WindowsFeature Data-Center-Bridging).InstallState)、稼働中の物理 NIC $(@(Physical).Count) 本。物理スイッチの LLDP / DCBX の設定はノードから自動で判定できません" }
            'x-svcversion' { $e = Get-SolutionUpdateEnvironment; Show "ソリューションの版 $($e.CurrentVersion)（サポート対象かは公式の情報で確認してください）" }
            'x-modules' { Same ('版: ' + (Modules 'Az.Accounts', 'Az.Resources', 'Az.StackHCI', 'AzStackHci.EnvironmentChecker') + ' / CLI ' + $(try { (az version 2>$null | ConvertFrom-Json).'azure-cli' } catch { 'なし' })) }
            'x-components' { $agent = try { (& "$env:ProgramFiles\AzureConnectedMachineAgent\azcmagent.exe" version) -join ' ' } catch { 'なし' }; Same ('Arc エージェント ' + $agent + ' / ' + (Modules 'Az.Accounts', 'Az.Resources', 'Az.StackHCI', 'AzStackHci.EnvironmentChecker', 'MOC', 'ArcHci')) }
            'x-subscription' { $h = Get-AzureStackHCI; Row ("$($h.RegistrationStatus)" -eq 'Registered' -and "$($h.ConnectionStatus)" -eq 'Connected') "登録 $($h.RegistrationStatus) / 接続 $($h.ConnectionStatus) / クラスター $($h.ClusterStatus)" }
            'x-rp' { $h = Get-AzureStackHCI; Show "リソース プロバイダーの登録はノードから確認できません。Azure ポータルのサブスクリプションで確認してください（Arc 登録: $($h.RegistrationStatus) / $($h.ConnectionStatus)）" }
            'x-arblock' { Show 'Azure 上の削除ロックはノードから確認できません。Azure ポータルで Arc リソース ブリッジの「ロック」を確認してください' }
            'x-bandwidth' { Show '速度の試験は、公式チェックだけが行います（試験用イメージのダウンロードはしません）' }
            'x-cliext' { $x = try { @((az extension list 2>$null | ConvertFrom-Json) | ForEach-Object { $_ } | ForEach-Object { "$($_.name) $($_.version)" }) -join ', ' } catch { '取得できません' }; Show "インストール済みの Azure CLI 拡張: $x" }
            'x-sbe' { $e = Get-SolutionUpdateEnvironment; $v = "$($e.CurrentSbeVersion)"; if (-not $v -or $v -eq '2.1.0.0') { Row $true "ベンダーの SBE はありません（版 $v）" } else { Show "SBE の版 $v（取得先への到達と対応は公式チェックで判定します）" } }
            default { Show "この項目の個別確認はありません: $Probe" }
        }
    } catch { Show "確認できませんでした: $($_.Exception.Message)" }
}
