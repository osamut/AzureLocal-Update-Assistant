[CmdletBinding()]
param(
    [string[]] $Nodes = @(),
    [int] $Port = 44592,
    [int] $RefreshSeconds = 300,
    [switch] $AskCredential,
    [switch] $NoBrowser
)
$parameters = @{ Nodes = $Nodes; Port = $Port; RefreshSeconds = $RefreshSeconds; NoBrowser = $NoBrowser }
if ($AskCredential) { $parameters.Credential = Get-Credential -Message 'Azure Local deployment user' }
& (Join-Path $PSScriptRoot 'AzureLocalCollectorServer.ps1') @parameters