<#
.SYNOPSIS
  Deploys OneBusAway for the MBTA to Azure from infra/main.bicep.

.DESCRIPTION
  Everything is created by the template; this script only orders the steps
  that a template cannot do by itself:

    1. Deploy the template without the server image (database, registry,
       monitoring, Container Apps environment).
    2. Create the database user the server signs in as
       (Initialize-Database.ps1).
    3. Build the server image on this computer and push it to the registry.
       Needs Docker Desktop running. Skipped with -Image.
    4. Deploy the template again with the image (server, the two scheduled
       checks, availability test, alerts), and run both checks once.

  You become the Microsoft Entra administrator of the database server: the
  account "az login" is using. The server itself signs in as the container
  app's managed identity and holds no password.

  Safe to run again on an existing deployment. Custom domains bound to the
  server are read from it and kept.

  With -WhatIf nothing is created: Azure reports what the full deployment
  would add, and Docker is not used.

  Running this for real creates resources that are billed.

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com -WhatIf

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com -Image oba-mbta-api:feed-20261127T215729Z
  # Redeploy the template with an image already in the registry and on this computer.

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com -Image oba-mbta-api:feed-20261127T215729Z -DbSignIn Password
  # The way back if identity sign-in ever fails: the database accepts passwords
  # again and the server is given one. Run without -DbSignIn to return.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$AlertEmail,
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$Location = 'centralus',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Monthly amount in USD for the budget alert. 0 leaves the budget out.
    [int]$BudgetAmount = 120,
    # Skip the build and deploy this image (repository:tag). It must be in the
    # registry, and on this computer so that its feed labels can be read.
    [string]$Image,
    [ValidateSet('ManagedIdentity', 'Password')]
    [string]$DbSignIn = 'ManagedIdentity',
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$template = Join-Path (Split-Path $PSScriptRoot -Parent) 'main.bicep'
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"

# The database administrator is whoever is deploying.
$adminName = (Invoke-Az account show --query user.name -o tsv | Out-String).Trim()
$adminObjectId = (Invoke-Az ad signed-in-user show --query id -o tsv | Out-String).Trim()
if (-not $adminObjectId) { throw 'Could not read the signed-in account from Microsoft Entra. Sign in with "az login" as a user.' }

$common = @{
    location          = $Location
    namePrefix        = $NamePrefix
    environmentSuffix = $EnvironmentSuffix
    alertEmail        = $AlertEmail
    budgetAmount      = $BudgetAmount
    dbAdminName       = $adminName
    dbAdminObjectId   = $adminObjectId
    dbSignIn          = $DbSignIn
}

# The template has to repeat the database server's current sign-in mode; see
# dbEntraOnlyNow in main.bicep. A server that does not exist yet counts as true.
function Get-EntraOnlyNow {
    $name = (Invoke-Az sql server list --resource-group $ResourceGroup --query '[0].name' -o tsv | Out-String).Trim()
    if (-not $name) { return $true }
    return (Invoke-Az sql server ad-only-auth get --resource-group $ResourceGroup --name $name --query azureAdOnlyAuthentication -o tsv | Out-String).Trim() -eq 'true'
}

# A redeployment replaces the ingress settings, so domains bound since the
# last one are read from the app and passed back in.
$domains = @()
$existing = (Invoke-Az containerapp list --resource-group $ResourceGroup --query "[?name=='$appName'].name" -o tsv | Out-String).Trim()
if ($existing -eq $appName) {
    Assert-SingleRevisionMode -ResourceGroup $ResourceGroup -AppName $appName
    $current = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName --query 'properties.configuration.ingress.customDomains'
    if ($current) { $domains = @($current | ForEach-Object { $_ }) }
}

if ($WhatIf) {
    # A placeholder image: enough for Azure to list what would be created.
    $parameterFile = New-ParameterFile ($common + @{
            dbEntraOnlyNow   = (Get-EntraOnlyNow)
            apiCustomDomains = $domains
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

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')

Write-Host '1/4 Deploying database, registry, monitoring and the Container Apps environment (about 5 minutes the first time)...'
$parameterFile = New-ParameterFile ($common + @{ dbEntraOnlyNow = (Get-EntraOnlyNow) })
try {
    $first = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-base-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$registryName = $first.registryName.value
$sqlServerName = $first.databaseServerName.value

Write-Host '2/4 Creating the database user the server signs in as...'
& (Join-Path $PSScriptRoot 'Initialize-Database.ps1') -ResourceGroup $ResourceGroup -NamePrefix $NamePrefix -DatabaseName $first.databaseName.value | Out-Host

# Only for the fallback. The password exists in this process, in the database
# server and in the container app's secret; it is never written to the
# repository or put on a command line.
$sqlLogin = ''
$sqlPassword = ''
if ($DbSignIn -eq 'Password') {
    Write-Host '    Password sign-in was asked for: giving the database server''s administrator login a new password...'
    $serverId = (Invoke-Az sql server show --resource-group $ResourceGroup --name $sqlServerName --query id -o tsv | Out-String).Trim()
    $sqlLogin = (Invoke-Az sql server show --resource-group $ResourceGroup --name $sqlServerName --query administratorLogin -o tsv | Out-String).Trim()
    $sqlPassword = New-RandomPassword
    $bodyFile = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-sql-{0}.json" -f [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($bodyFile, (@{ properties = @{ administratorLoginPassword = $sqlPassword } } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    try {
        Invoke-Az rest --method patch --url "https://management.azure.com${serverId}?api-version=2021-11-01" --body "@$bodyFile" | Out-Null
    }
    finally { Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue }
    Invoke-Az sql server wait --resource-group $ResourceGroup --name $sqlServerName --custom "state=='Ready'" | Out-Null
}

if ($Image) {
    Write-Host "3/4 Using $Image, already in the registry."
    $labels = (& docker image inspect $Image --format '{{json .Config.Labels}}' 2>$null | Out-String).Trim()
    if (-not $labels) { throw "$Image is not on this computer, so its feed labels cannot be read. Pull it first, or run without -Image." }
    $labels = $labels | ConvertFrom-Json
    $build = [pscustomobject]@{
        Image            = $Image
        FeedLastModified = $labels.'org.onebusaway.mbta.feed-last-modified'
        FeedEndDate      = $labels.'org.onebusaway.mbta.feed-end-date'
    }
    $image = $Image
}
else {
    Write-Host '3/4 Building the server image and pushing it to the registry (about 5 to 15 minutes)...'
    $build = & (Join-Path $PSScriptRoot 'Build-BundleImage.ps1')
    $image = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image
}

Write-Host '4/4 Deploying the server, the scheduled checks, the availability test and the alerts...'
$parameterFile = New-ParameterFile ($common + @{
        apiImage         = $image
        feedLastModified = $build.FeedLastModified
        feedEndDate      = $build.FeedEndDate
        revisionSuffix   = "d$stamp"
        apiCustomDomains = $domains
        dbEntraOnlyNow   = (Get-EntraOnlyNow)
        dbSqlLogin       = $sqlLogin
        dbPassword       = $sqlPassword
    })
try {
    $second = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-app-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$sqlPassword = $null

$apiUrl = $second.apiUrl.value

Write-Host "Waiting for $apiUrl to answer..."
$answering = Wait-ForApi -ApiUrl $apiUrl

# Run both checks once now. Otherwise the "needs attention" alert would report
# silence until their first scheduled runs. After the wait, because the
# database check reads a table the server creates when it first starts.
Invoke-Az containerapp job start --resource-group $ResourceGroup --name $second.feedCheckJobName.value | Out-Null
Invoke-Az containerapp job start --resource-group $ResourceGroup --name $second.dbCheckJobName.value | Out-Null

[pscustomobject]@{
    ApiUrl        = $apiUrl
    Answering     = $answering
    Image         = $image
    FeedEndDate   = $build.FeedEndDate
    DbSignIn      = $DbSignIn
    ResourceGroup = $ResourceGroup
    PhoneLink     = 'onebusaway://add-region?name=MBTA%20Test&oba-url=' + [uri]::EscapeDataString($apiUrl)
}