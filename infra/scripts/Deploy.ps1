<#
.SYNOPSIS
  Deploys OneBusAway for the MBTA to Azure from infra/main.bicep, and moves a
  running deployment to a new server image.

.DESCRIPTION
  The server is Maglev. It fetches the MBTA's schedule by itself once a day,
  and its image carries the schedule that was current when it was built, so
  that it starts quickly. Everything is created by the template; this script
  only orders the steps that a template cannot do by itself:

    1. Deploy the template without the server image (registry, monitoring,
       Container Apps environment).
    2. Build the server image from the MBTA's current feed on this computer
       and push it to the registry. Needs Docker Desktop running. With
       -BuildInRegistry the image is built in the registry and Docker is not
       needed. Skipped with -Image.
    3. Deploy the template again with the image (server, feed check,
       availability test, alerts). On a running deployment this starts a new
       revision of the server that gets no requests yet.
    4. Check the new revision on its own address, then give it all traffic
       and stop the previous one (Switch-Revision.ps1).

  A new MBTA feed needs no run of this script: the server takes it by itself.
  Run it again after changing anything in infra/maglev (the Maglev commit is
  pinned in Build-MaglevImage.ps1), or when the "schedule needs attention"
  alert says the server has stopped updating itself. Custom domains, the
  shares of traffic and the API keys are read from the running app and kept.

  The API keys the server accepts are the phone apps' two, listed in
  infra/maglev/config.json, and any others given once with -ExtraApiKeys.
  They are held in the app's secret maglev-api-keys and nowhere else.

  With -WhatIf nothing is created: Azure reports what the full deployment
  would change, and Docker is not used.

  Running this for real creates resources that are billed.

.EXAMPLE
  .\Deploy.ps1 -WhatIf

.EXAMPLE
  .\Deploy.ps1 -AlertEmail you@example.com
  # A first deployment. Later runs read the address from the existing alerts.

.EXAMPLE
  .\Deploy.ps1
  # A new image: build, push, start a new revision, check it, switch to it.

.EXAMPLE
  .\Deploy.ps1 -Image oba-mbta-maglev:feed-20261222T232227Z-b16df09-76773446
  # Redeploy the template with an image already in the registry.

.EXAMPLE
  .\Deploy.ps1 -Image oba-mbta-maglev:<tag> -NoSwitch
  # Start the new revision and leave it with no requests, to look at it first.
  # Then:  .\Switch-Revision.ps1 -Revision <the revision it printed>
#>
[CmdletBinding()]
param(
    # Where alert emails go. Needed the first time; later it is read from the
    # deployment itself.
    [string]$AlertEmail,
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$Location = 'centralus',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Monthly amount in USD for the budget alert. 0 leaves the budget out.
    [int]$BudgetAmount = 120,
    # Skip the build and deploy this image (repository:tag), which must be in
    # the registry.
    [string]$Image,
    # Build the image in the registry, as a registry task, and not on this computer.
    # Needs no Docker here; costs a few cents.
    [switch]$BuildInRegistry,
    # Stop after starting the new revision: it runs with no requests until
    # Switch-Revision.ps1 gives it traffic.
    [switch]$NoSwitch,
    # API keys to accept beyond the two in infra/maglev/config.json. Give them
    # once; later runs keep whatever the app's secret holds.
    [string[]]$ExtraApiKeys,
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$infraDir = Split-Path $PSScriptRoot -Parent
$template = Join-Path $infraDir 'main.bicep'
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"

if (-not $AlertEmail) {
    $groups = (Invoke-Az monitor action-group list --resource-group $ResourceGroup --query "[?name=='ag-$NamePrefix'].emailReceivers[0].emailAddress" -o tsv | Out-String).Trim()
    if (-not $groups) { throw 'Give -AlertEmail, the address alert emails are sent to. No existing deployment was found to read it from.' }
    $AlertEmail = $groups
}

$common = @{
    location          = $Location
    namePrefix        = $NamePrefix
    environmentSuffix = $EnvironmentSuffix
    alertEmail        = $AlertEmail
    budgetAmount      = $BudgetAmount
}

# A redeployment replaces the ingress settings and the secrets, so the bound
# domains, the shares of traffic and the keys are read from the app and passed
# back in.
$domains = @()
$traffic = @()
$apiKeys = ''
$protectedKey = ''
$existing = (Invoke-Az containerapp list --resource-group $ResourceGroup --query "[?name=='$appName'].name" -o tsv | Out-String).Trim()
if ($existing -eq $appName) {
    $app = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
    $ingress = $app.properties.configuration.ingress
    if ($ingress.customDomains) { $domains = @($ingress.customDomains | ForEach-Object { $_ }) }

    # Shares must be held by name before a new revision appears. If any is
    # promised to "the newest revision", the new one would get requests the
    # moment it exists, before it can answer.
    $toNewest = @($ingress.traffic | Where-Object { $_.latestRevision -and $_.weight -gt 0 })
    if (($app.properties.configuration.activeRevisionsMode -ne 'Multiple' -or $toNewest) -and -not $WhatIf) {
        $serving = $app.properties.latestReadyRevisionName
        Write-Host "Putting $appName in multiple-revision mode with $serving holding all traffic by name..."
        Invoke-Az containerapp revision set-mode --resource-group $ResourceGroup --name $appName --mode multiple | Out-Null
        Invoke-Az containerapp ingress traffic set --resource-group $ResourceGroup --name $appName --revision-weight "$serving=100" | Out-Null
        $ingress = (Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName).properties.configuration.ingress
    }
    # Only revisions that are running are passed back. A label can be left
    # pointing at a stopped revision (Azure does this when the app is switched
    # to single-revision mode), and that entry means nothing to a deployment.
    $running = @(Invoke-AzJson containerapp revision list --resource-group $ResourceGroup --name $appName --query '[].name' | ForEach-Object { $_ })
    $traffic = @($ingress.traffic | Where-Object { $_.latestRevision -or $running -contains $_.revisionName } | ForEach-Object {
            $entry = @{ weight = [int]$_.weight }
            if ($_.latestRevision) { $entry.latestRevision = $true } else { $entry.revisionName = $_.revisionName }
            if ($_.label) { $entry.label = $_.label }
            $entry
        })

    $secretNames = @($app.properties.configuration.secrets | ForEach-Object { $_.name })
    if (-not $WhatIf) {
        if ($secretNames -contains 'maglev-api-keys' -and -not $ExtraApiKeys) {
            $apiKeys = (Invoke-Az containerapp secret show --resource-group $ResourceGroup --name $appName --secret-name maglev-api-keys --query value -o tsv | Out-String).Trim()
        }
        if ($secretNames -contains 'maglev-protected-api-key') {
            $protectedKey = (Invoke-Az containerapp secret show --resource-group $ResourceGroup --name $appName --secret-name maglev-protected-api-key --query value -o tsv | Out-String).Trim()
        }
    }
}
if (-not $apiKeys) {
    $publicKeys = @((Get-Content (Join-Path $infraDir 'maglev\config.json') -Raw | ConvertFrom-Json).'api-keys')
    $apiKeys = @($publicKeys + @($ExtraApiKeys | Where-Object { $_ }) | Select-Object -Unique) -join ','
}
# Maglev will not start without one. Nothing uses it; it guards the listing of problem reports.
if (-not $protectedKey) { $protectedKey = New-RandomPassword -Length 40 }

if ($WhatIf) {
    # Placeholders for the image and the secrets: enough for Azure to list what would change.
    $parameterFile = New-ParameterFile ($common + @{
            apiCustomDomains = $domains
            apiTraffic       = $traffic
            apiImage         = $(if ($Image) { $Image } else { 'oba-mbta-maglev:what-if' })

            apiKeys          = 'what-if'
            protectedApiKey  = 'what-if'
            revisionSuffix   = 'whatif'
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

Write-Host '1/4 Deploying registry, monitoring and the Container Apps environment (about 5 minutes the first time)...'
$parameterFile = New-ParameterFile $common
try {
    $first = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-base-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$registryName = $first.registryName.value

if ($Image) {
    Write-Host "2/4 Using $Image, already in the registry."
    $serverImage = $Image
}
else {
    Write-Host '2/4 Building the server image with the current feed imported, and pushing it to the registry (about 5 minutes)...'
    if ($BuildInRegistry) {
        $build = & (Join-Path $PSScriptRoot 'Build-MaglevImage.ps1') -Registry $registryName
        $serverImage = $build.Image
    }
    else {
        $build = & (Join-Path $PSScriptRoot 'Build-MaglevImage.ps1')
        $serverImage = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image
    }
}

Write-Host '3/4 Deploying the server, the feed check, the availability test and the alerts...'
$parameterFile = New-ParameterFile ($common + @{
        apiImage         = $serverImage

        revisionSuffix   = "d$stamp"
        apiCustomDomains = $domains
        apiTraffic       = $traffic
        apiKeys          = $apiKeys
        protectedApiKey  = $protectedKey
    })
try {
    $second = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-app-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }
$apiKeys = $null
$protectedKey = $null

if ($NoSwitch) {
    Write-Host "4/4 Left out: $appName--d$stamp is starting and has no requests."
    return [pscustomobject]@{
        Image    = $serverImage
        Revision = "$appName--d$stamp"
        Next     = ".\infra\scripts\Switch-Revision.ps1 -Revision d$stamp   # waits for it, checks it on its own address, then gives it all traffic"
    }
}

Write-Host '4/4 Checking the new revision on its own address, then giving it all traffic...'
$serving = & (Join-Path $PSScriptRoot 'Switch-Revision.ps1') -ResourceGroup $ResourceGroup -NamePrefix $NamePrefix `
    -EnvironmentSuffix $EnvironmentSuffix -Revision "$appName--d$stamp"

$apiUrl = $second.apiUrl.value
$answering = Wait-ForApi -ApiUrl $apiUrl -TimeoutSeconds 120

# Run the feed check once now, so the alert reads this revision's feed and
# not the previous one's until the next check.
Invoke-Az containerapp job start --resource-group $ResourceGroup --name $second.feedCheckJobName.value | Out-Null

[pscustomobject]@{
    ApiUrl      = $apiUrl
    Answering   = $answering
    Image       = $serverImage
    Serving     = $serving.Serving
    CheckUrl    = $serving.CheckUrl
    # The revisions before this one, newest first:  .\Switch-Revision.ps1 -Revision <name>  goes back.
    Earlier     = $serving.Earlier
    PhoneLink   = 'onebusaway://add-region?name=MBTA%20Test&oba-url=' + [uri]::EscapeDataString($apiUrl)
}
