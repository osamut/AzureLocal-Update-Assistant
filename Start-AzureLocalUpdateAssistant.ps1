[CmdletBinding()]
param(
    [string[]] $Nodes = @(),
    [int] $Port = 44592,
    [int] $RefreshSeconds = 300,
    [switch] $AskCredential
)
$parameters = @{ Nodes = $Nodes; Port = $Port; RefreshSeconds = $RefreshSeconds }
if ($AskCredential) { $parameters.Credential = Get-Credential -Message 'Azure Local deployment user' }
& (Join-Path $PSScriptRoot 'AzureLocalCollectorServer.ps1') @parameters