[pscustomobject]@{
    capturedAtUtc = [datetime]::UtcNow.ToString('o')
    environment = @{ state = 'Ready'; healthState = 'Failure' }
    updates = @(); clusterNodes = @(); failureHistory = @(); validators = @()
    checkFiles = @{
        scope = 'System'; finishedUtc = [datetime]::UtcNow.AddMinutes(-1).ToString('o')
        results = @(
            @{ title = 'CPU'; status = 'FAILURE'; severity = 'CRITICAL'; target = 'cluster'; detail = 'The server has CPU usage consistently exceeding 50%.'; fileName = 'HealthCheckResult.EnvironmentChecker.20261229.json'; fileHash = ('A' * 64); itemIndex = 0 },
            @{ title = 'Storage'; status = 'FAILURE'; severity = 'CRITICAL'; target = 'pool'; detail = 'The storage pool is running out of capacity.'; fileName = 'HealthCheckResult.EnvironmentChecker.20261229.json'; fileHash = ('A' * 64); itemIndex = 1 }
        )
    }
}
