<#
.SYNOPSIS
  Rebuilds the server image from the MBTA's current schedule feed and switches
  the running server to it.

.DESCRIPTION
  Run this when the "schedule needs attention" alert says a new feed has been
  published. Needs Docker Desktop running. It does not touch the template, the
  database or any secret.

  Container Apps starts the new image alongside the old one and moves traffic
  only once the new one answers, so the server stays up during the switch.

.EXAMPLE
  .\Update-Bundle.ps1
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Rebuild and redeploy even if the running server already has this feed.
    [switch]$Force
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"
$jobName = "caj-$NamePrefix-feedcheck$EnvironmentSuffix"
$dbCheckJobName = "caj-$NamePrefix-dbcheck$EnvironmentSuffix"

$app = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
$container = $app.properties.template.containers[0]
$deployedFeed = ($container.env | Where-Object { $_.name -eq 'FEED_LAST_MODIFIED' }).value
$registryLoginServer = $container.image.Split('/')[0]
$registryName = $registryLoginServer.Split('.')[0]

$build = & (Join-Path $PSScriptRoot 'Build-BundleImage.ps1')
if ($build.FeedLastModified -eq $deployedFeed -and -not $Force) {
    Write-Host "The running server already has the current feed ($deployedFeed). Nothing to do."
    return
}

$image = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image
$remoteImage = "$registryLoginServer/$image"
$feedSettings = @("FEED_LAST_MODIFIED=$($build.FeedLastModified)", "FEED_END_DATE=$($build.FeedEndDate)")
$suffix = 'u' + (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')

Write-Host "Switching $appName to $image..."
Invoke-Az containerapp update --resource-group $ResourceGroup --name $appName --image $remoteImage `
    --revision-suffix $suffix --set-env-vars @feedSettings | Out-Null
Invoke-Az containerapp job update --resource-group $ResourceGroup --name $jobName --image $remoteImage `
    --set-env-vars @feedSettings | Out-Null
# The hourly database check runs from the same image.
Invoke-Az containerapp job update --resource-group $ResourceGroup --name $dbCheckJobName --image $remoteImage | Out-Null

$apiUrl = "https://$($app.properties.configuration.ingress.fqdn)"
$answering = Wait-ForApi -ApiUrl $apiUrl
$latest = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName

[pscustomobject]@{
    ApiUrl                = $apiUrl
    Answering             = $answering
    Image                 = $image
    FeedEndDate           = $build.FeedEndDate
    LatestRevision        = $latest.properties.latestRevisionName
    # If these differ, the new revision did not become ready and the previous
    # one is still serving.
    LatestReadyRevision   = $latest.properties.latestReadyRevisionName
}
