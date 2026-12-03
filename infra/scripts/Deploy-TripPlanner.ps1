<#
.SYNOPSIS
  Builds the trip planner image, pushes it to the registry and deploys
  infra/otp.bicep. Touches only the trip planner's own container app.

.EXAMPLE
  .\Deploy-TripPlanner.ps1 -WhatIf      # shows what would change, creates nothing
  .\Deploy-TripPlanner.ps1
  .\Deploy-TripPlanner.ps1 -GraphFromImage oba-mbta-otp:feed-20261127T215729Z   # new configuration, same schedule
  .\Deploy-TripPlanner.ps1 -Image oba-mbta-otp:feed-20261127T215729Z   # redeploy an image already in the registry
  .\Deploy-TripPlanner.ps1 -AppInsights   # also record requests in Application Insights (slow wake-up; see README)
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Skip the build and deploy this image, which must already be in the registry.
    [string]$Image,
    # Build with the graph of this earlier image instead of the newest schedule.
    [string]$GraphFromImage,
    # Load the Application Insights agent. Leave it out to deploy without it.
    [switch]$AppInsights,
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$template = Join-Path (Split-Path $PSScriptRoot -Parent) 'otp.bicep'
$appName = "ca-$NamePrefix-otp$EnvironmentSuffix"
$registryName = (Invoke-Az acr list --resource-group $ResourceGroup --query '[0].name' -o tsv | Out-String).Trim()
if (-not $registryName) { throw "No container registry in $ResourceGroup. Run Deploy.ps1 first." }

if (-not $Image) {
    if ($WhatIf) {
        $Image = 'oba-mbta-otp:what-if'
    }
    else {
        $buildArguments = @{}
        if ($GraphFromImage) { $buildArguments.GraphFromImage = $GraphFromImage }
        $build = & (Join-Path $PSScriptRoot 'Build-TripPlannerImage.ps1') @buildArguments
        $Image = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image
    }
}

# A redeployment replaces the ingress settings, so domains bound since the last
# one are read from the app and passed back in.
$domains = @()
$existing = (Invoke-Az containerapp list --resource-group $ResourceGroup --query "[?name=='$appName'].name" -o tsv | Out-String).Trim()
if ($existing -eq $appName) {
    $current = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName --query 'properties.configuration.ingress.customDomains'
    if ($current) { $domains = @($current | ForEach-Object { $_ }) }
}

$parameterFile = New-ParameterFile @{
    namePrefix     = $NamePrefix
    environmentSuffix = $EnvironmentSuffix
    image          = $Image
    revisionSuffix = 'd' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    customDomains  = $domains
    enableAppInsights = [bool]$AppInsights
}
try {
    if ($WhatIf) {
        Invoke-Az deployment group what-if --resource-group $ResourceGroup --template-file $template --parameters "@$parameterFile"
        return
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $result = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-otp-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }

[pscustomobject]@{
    Image                = $Image
    Url                  = "https://$($result.fqdn.value)"
    DomainVerificationId = $result.domainVerificationId.value
}
