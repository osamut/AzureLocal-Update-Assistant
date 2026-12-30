$ErrorActionPreference = 'Stop'
$base = Split-Path $PSScriptRoot -Parent
$temp = Join-Path ([IO.Path]::GetTempPath()) ('data-server-' + [guid]::NewGuid().ToString('N'))
$socket = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback), 0
$socket.Start(); $port = $socket.LocalEndpoint.Port; $socket.Stop()
$proc = $null
function Assert($Condition, $Message) { if (-not $Condition) { throw "Assertion failed: $Message" } }
function Post($Body) {
    Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/task" -Method Post -Headers @{ 'X-Assistant' = '1' } -ContentType 'application/json' -Body (ConvertTo-Json $Body -Depth 10)
}
function Wait-Task($Name) {
    foreach ($n in 1..60) {
        Start-Sleep -Milliseconds 250
        $status = Invoke-RestMethod "http://127.0.0.1:$port/api/status"
        $task = $status.tasks.$Name
        if (-not $task.running -and $task.completedUtc) {
            if ($task.error) { throw $task.error }
            return $task.result
        }
    }
    throw "Timeout waiting for $Name"
}
try {
    New-Item -ItemType Directory -Path $temp | Out-Null
    Copy-Item -Path (Join-Path $base '*.ps1'), (Join-Path $base '*.html'), (Join-Path $base '*.json') -Destination $temp
    $args = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $temp 'AzureLocalCollectorServer.ps1') + '"'), '-Nodes', 'NODE1', '-Port', "$port", '-NoBrowser', '-TestCollector', ('"' + (Join-Path $PSScriptRoot 'data-test-collector.ps1') + '"'), '-TestTasks', ('"' + (Join-Path $PSScriptRoot 'data-test-task.ps1') + '"'))
    $proc = Start-Process -FilePath powershell.exe -ArgumentList $args -PassThru -WindowStyle Hidden
    $status = $null
    foreach ($n in 1..80) {
        Start-Sleep -Milliseconds 250
        try { $status = Invoke-RestMethod "http://127.0.0.1:$port/api/status"; if ($status.hasSnapshot) { break } } catch {}
    }
    Assert ($status.hasSnapshot) 'fixture server collected snapshot'
    $identity = @{ fileName = 'HealthCheckResult.EnvironmentChecker.20261229.json'; fileHash = ('A' * 64); itemIndex = 0 }
    $rejected = $false
    try { Post @{ task = 'datawrite'; what = 'row'; items = @($identity) } | Out-Null } catch { $rejected = $true }
    Assert $rejected 'write without the warning confirmation rejected'
    $rejected = $false
    try { Post @{ task = 'datawrite'; what = 'row'; confirmed = $true; items = @(@{ fileName = $identity.fileName; fileHash = ('B' * 64); itemIndex = 0 }) } | Out-Null } catch { $rejected = $true }
    Assert $rejected 'unknown record rejected'
    Post @{ task = 'datawrite'; what = 'row'; confirmed = $true; items = @($identity) } | Out-Null
    $result = Wait-Task 'datawrite'
    Assert ($result.count -eq 1) 'selected record written'
    Write-Output 'Data server fixtures passed.'
} finally {
    if ($proc -and -not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
