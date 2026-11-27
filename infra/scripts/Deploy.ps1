<#
.SYNOPSIS
  Deploys OneBusAway for the MBTA to Azure from infra/main.bicep.

.DESCRIPTION
  Everything is created by the template; this script only orders the steps
  that a template cannot do by itself:

    1. Deploy the template without the server image (network, database,
       registry, monitoring, Container Apps environment).
    2. Restart the database once if a setting is waiting for a restart.
    3. Build the server image on this computer and push it to the registry.
       Needs Docker Desktop running.
    4. Deploy the template again with the image (server, daily feed check,
       availability test, alerts).

  With -WhatIf nothing is created: Azure reports what the full deployment
  would add, and Docker is not used.

  Running this for real creates resources that are billed.

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com -WhatIf

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$AlertEmail,
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$Location = 'centralus',
    # Monthly amount in USD for the budget alert. 0 leaves the budget out.
    [int]$BudgetAmount = 120,
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$template = Join-Path (Split-Path $PSScriptRoot -Parent) 'main.bicep'

$common = @{
    location     = $Location
    alertEmail   = $AlertEmail
    budgetAmount = $BudgetAmount
}

if ($WhatIf) {
    # A throwaway password and a placeholder image: enough for Azure to list
    # what would be created.
    $parameterFile = New-ParameterFile ($common + @{
            dbAdminPassword  = New-RandomPassword
            apiImage         = 'oba-mbta-api:what-if'
            feedLastModified = 'what-if'
            feedEndDate      = '20000101'
        })
    try {
        & (Get-AzCli) deployment group what-if --resource-group $ResourceGroup --name 'oba-mbta-what-if' `
            --template-file $template --parameters "@$parameterFile"
        if ($LASTEXITCODE -ne 0) { throw "what-if failed (exit code $LASTEXITCODE)." }
    }
    finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
    return
}

# The password exists only in this process and, once deployed, in the database
# and the container app's secret. It is never written to the repository.
$dbPassword = New-RandomPassword
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')

Write-Host '1/4 Deploying network, database, registry and monitoring (about 10 to 15 minutes)...'
$parameterFile = New-ParameterFile ($common + @{ dbAdminPassword = $dbPassword })
try {
    # Azure can report the new virtual network as "not found" to the private
    # DNS link for a few seconds after creating it. A second attempt picks up
    # where the first stopped.
    foreach ($attempt in 1, 2) {
        try {
            $first = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-base-$stamp-$attempt" `
                --template-file $template --parameters "@$parameterFile" --query properties.outputs
            break
        }
        catch {
            if ($attempt -eq 2) { throw }
            Write-Host '    First attempt failed; trying once more...'
        }
    }
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$registryName = $first.registryName.value
$databaseName = $first.databaseServerName.value

Write-Host '2/4 Checking whether the database needs a restart for its settings...'
$pending = Invoke-AzJson postgres flexible-server parameter show --resource-group $ResourceGroup `
    --server-name $databaseName --name max_connections
if ($pending.isConfigPendingRestart) {
    Invoke-Az postgres flexible-server restart --resource-group $ResourceGroup --name $databaseName | Out-Null
    Write-Host '    Database restarted.'
}

Write-Host '3/4 Building the server image and pushing it to the registry (about 5 to 15 minutes)...'
$build = & (Join-Path $PSScriptRoot 'Build-BundleImage.ps1')
$image = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image

Write-Host '4/4 Deploying the server, the feed check, the availability test and the alerts...'
$parameterFile = New-ParameterFile ($common + @{
        dbAdminPassword  = $dbPassword
        apiImage         = $image
        feedLastModified = $build.FeedLastModified
        feedEndDate      = $build.FeedEndDate
        revisionSuffix   = "d$stamp"
    })
try {
    $second = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-app-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$dbPassword = $null

$apiUrl = $second.apiUrl.value

# Run the feed check once now. Otherwise the "schedule needs attention" alert
# would report silence until the job's first scheduled run tomorrow morning.
Invoke-Az containerapp job start --resource-group $ResourceGroup --name $second.feedCheckJobName.value | Out-Null

Write-Host "Waiting for $apiUrl to answer..."
$answering = Wait-ForApi -ApiUrl $apiUrl

[pscustomobject]@{
    ApiUrl        = $apiUrl
    Answering     = $answering
    Image         = $image
    FeedEndDate   = $build.FeedEndDate
    ResourceGroup = $ResourceGroup
    PhoneLink     = 'onebusaway://add-region?name=MBTA%20Test&oba-url=' + [uri]::EscapeDataString($apiUrl)
}
