param($Name, $Arguments)
switch ($Name) {
    'recheck' { [pscustomobject]@{ rows = @([pscustomobject]@{ node = 'NODE1'; ok = $true; detail = "fixture $($Arguments.probe) $(@($Arguments.urls) -join ',')"; total = 0; free = 0 }); complete = $true; problems = @() } }
    'datawrite' { [pscustomobject]@{ count = @($Arguments.selections).Count; restarted = $false; restartError = '' } }
    default { [pscustomobject]@{ running = $false } }
}