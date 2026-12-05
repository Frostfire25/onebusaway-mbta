<#
.SYNOPSIS
  Shows whether the Maglev test app is running, and turns it off or on.

.DESCRIPTION
  The test app is not the server the phones use. It has three states:
    Awake   at least one replica is running and being billed.
    Asleep  no replica; nothing is billed. The next request wakes it.
    Off     stopped; nothing is billed and nothing can wake it.

.EXAMPLE
  .\Set-MaglevTest.ps1            # show the state
  .\Set-MaglevTest.ps1 -State Off
  .\Set-MaglevTest.ps1 -State On  # start it and wait until it answers
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'On', 'Off')]
    [string]$State = 'Status',
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$AppName = 'ca-oba-mbta-maglev-test'
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$subscription = (Invoke-Az account show --query id -o tsv | Out-String).Trim()
$appId = "/subscriptions/$subscription/resourceGroups/$ResourceGroup/providers/Microsoft.App/containerApps/$AppName"
$apiVersion = '2025-01-01'

function Get-MaglevTestState {
    $app = Invoke-AzJson rest --method get --url "https://management.azure.com${appId}?api-version=$apiVersion"
    # Names as text, one per line: an empty JSON list does not survive
    # PowerShell's conversion as "no items".
    $replicas = @(Invoke-Az containerapp replica list --resource-group $ResourceGroup --name $AppName --query '[].name' -o tsv | Where-Object { "$_".Trim() })
    $name = if ($app.properties.runningStatus -eq 'Stopped') { 'Off' } elseif ($replicas.Count -eq 0) { 'Asleep' } else { 'Awake' }
    [pscustomobject]@{
        State    = $name
        Replicas = $replicas.Count
        Billing  = if ($name -eq 'Awake') { 'yes, while awake' } else { 'no' }
        Url      = "https://$($app.properties.configuration.ingress.fqdn)"
    }
}

switch ($State) {
    'Off' {
        Invoke-Az rest --method post --url "https://management.azure.com$appId/stop?api-version=$apiVersion" | Out-Null
        $deadline = (Get-Date).AddMinutes(3)
        do { Start-Sleep -Seconds 10; $now = Get-MaglevTestState } until (($now.State -eq 'Off' -and $now.Replicas -eq 0) -or (Get-Date) -gt $deadline)
        $now
    }
    'On' {
        Invoke-Az rest --method post --url "https://management.azure.com$appId/start?api-version=$apiVersion" | Out-Null
        $url = (Get-MaglevTestState).Url
        Write-Host 'Waiting for Maglev to answer'
        if (-not (Wait-ForApi -ApiUrl $url -TimeoutSeconds 300)) { throw 'Maglev did not answer within five minutes.' }
        Get-MaglevTestState
    }
    default { Get-MaglevTestState }
}
