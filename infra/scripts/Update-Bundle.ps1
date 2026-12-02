<#
.SYNOPSIS
  Rebuilds the server image from the MBTA's current schedule feed and switches
  the running server to it.

.DESCRIPTION
  Run this when the "schedule or database needs attention" alert says a new
  feed has been published, or after changing anything in infra/image (for
  example the route short-name rule in route_short_names.py). Needs Docker
  Desktop running. It does not touch the template, the database or any secret.

  The image tag names both the feed and the build recipe, so each of those
  cases produces a new tag and the previous image stays in the registry. To go
  back to it:

    az containerapp update -g rg-oba-mbta -n ca-oba-mbta-api-v2 --image <registry>/oba-mbta-api:<previous tag>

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
    # Redeploy even if the running server already runs this exact image.
    [switch]$Force
)

. (Join-Path $PSScriptRoot 'Common.ps1')
$appName = "ca-$NamePrefix-api$EnvironmentSuffix"
$jobName = "caj-$NamePrefix-feedcheck$EnvironmentSuffix"
$dbCheckJobName = "caj-$NamePrefix-dbcheck$EnvironmentSuffix"

Assert-SingleRevisionMode -ResourceGroup $ResourceGroup -AppName $appName
$app = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
$container = $app.properties.template.containers[0]
$registryLoginServer = $container.image.Split('/')[0]
$registryName = $registryLoginServer.Split('.')[0]
$deployedImage = $container.image.Substring($registryLoginServer.Length + 1)

$build = & (Join-Path $PSScriptRoot 'Build-BundleImage.ps1')
if ($build.Image -eq $deployedImage -and -not $Force) {
    Write-Host "The running server already runs $deployedImage (current feed, current recipe). Nothing to do."
    return
}
Write-Host "Running now: $deployedImage"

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

# The previous revision keeps answering until the new one passes its probes,
# so "the address answers" says nothing yet. Wait for the new revision itself.
Write-Host 'Waiting for the new revision to become ready (a few minutes)...'
$deadline = (Get-Date).AddMinutes(15)
do {
    Start-Sleep -Seconds 15
    $latest = Invoke-AzJson containerapp show --resource-group $ResourceGroup --name $appName
} until ($latest.properties.latestReadyRevisionName -eq $latest.properties.latestRevisionName -or (Get-Date) -gt $deadline)

$apiUrl = "https://$($app.properties.configuration.ingress.fqdn)"
$answering = Wait-ForApi -ApiUrl $apiUrl -TimeoutSeconds 120

[pscustomobject]@{
    ApiUrl                = $apiUrl
    Answering             = $answering
    Image                 = $image
    PreviousImage         = $deployedImage
    FeedEndDate           = $build.FeedEndDate
    LatestRevision        = $latest.properties.latestRevisionName
    # If these differ, the new revision did not become ready and the previous
    # one is still serving.
    LatestReadyRevision   = $latest.properties.latestReadyRevisionName
}
