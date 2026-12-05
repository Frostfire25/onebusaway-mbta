<#
.SYNOPSIS
  Builds the Maglev test image, pushes it to the registry and deploys
  infra/maglev-test.bicep. Touches only the test app and its own identity.

.DESCRIPTION
  This is NOT how the server the phones use is deployed or sized: that is
  Deploy.ps1 and main.bicep, which this script does not involve. The test app
  is a separate container app, stopped since 2026-12-03.

  The first run also creates the app's identity and its right to pull images
  from the registry.

  Each run generates a new "protected" API key, which Maglev requires to start,
  and stores it only in the app's secret maglev-protected-api-key.

.EXAMPLE
  .\Deploy-MaglevTest.ps1 -WhatIf      # shows what would change, creates nothing
  .\Deploy-MaglevTest.ps1
  .\Deploy-MaglevTest.ps1 -Image oba-mbta-maglev:feed-20261201T203336Z-91aa055-fbeab8ce   # an image already in the registry
  .\Deploy-MaglevTest.ps1 -MinReplicas 1   # keep one instance running all the time (billed all the time)
  .\Deploy-MaglevTest.ps1 -Cpu 0.5 -MaxReplicas 1   # a smaller test; memory follows at 2 GiB per vCPU
  .\Deploy-MaglevTest.ps1 -Remove      # delete the app and its identity
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Skip the build and deploy this image, which must already be in the registry.
    [string]$Image,
    # 0 lets it sleep when unused; 1 keeps one instance running.
    [ValidateSet(0, 1)]
    [int]$MinReplicas = 0,
    # Seconds without a request before it goes to sleep.
    [int]$SleepAfterSeconds = 3600,
    # vCPU. The Consumption plan fixes the memory at 2 GiB per vCPU. The
    # default is the server's base: 1 vCPU and 2 GiB.
    [ValidateSet('0.25', '0.5', '0.75', '1')]
    [string]$Cpu = '1',
    # Most instances that may run at once, as for the server.
    [ValidateSet(1, 2)]
    [int]$MaxReplicas = 2,
    # Optional: the trip planner's GraphQL address, added to the phone link.
    [string]$TripPlannerUrl,
    [switch]$WhatIf,
    [switch]$Remove
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$template = Join-Path (Split-Path $PSScriptRoot -Parent) 'maglev-test.bicep'
$appName = "ca-$NamePrefix-maglev-test"
$identityName = "id-$NamePrefix-maglev-test"
$registryName = (Invoke-Az acr list --resource-group $ResourceGroup --query '[0].name' -o tsv | Out-String).Trim()
if (-not $registryName) { throw "No container registry in $ResourceGroup. Run Deploy.ps1 first." }

$appExists = ((Invoke-Az containerapp list --resource-group $ResourceGroup --query "[?name=='$appName'].name" -o tsv | Out-String).Trim() -eq $appName)
$principalId = (Invoke-Az identity list --resource-group $ResourceGroup --query "[?name=='$identityName'].principalId" -o tsv | Out-String).Trim()

if ($Remove) {
    if ($WhatIf) {
        Write-Host "Would delete: container app $appName (exists: $appExists), identity $identityName and its right to pull from $registryName (exists: $([bool]$principalId))."
        return
    }
    if ($appExists) {
        Write-Host "Deleting $appName..."
        Invoke-Az containerapp delete --resource-group $ResourceGroup --name $appName --yes | Out-Null
    }
    if ($principalId) {
        $registryId = (Invoke-Az acr show --name $registryName --query id -o tsv | Out-String).Trim()
        Write-Host "Deleting $identityName and its right to pull from $registryName..."
        Invoke-Az role assignment delete --assignee $principalId --scope $registryId | Out-Null
        Invoke-Az identity delete --resource-group $ResourceGroup --name $identityName | Out-Null
    }
    [pscustomobject]@{
        Deleted    = @($(if ($appExists) { $appName }), $(if ($principalId) { $identityName })) | Where-Object { $_ }
        StillThere = "The images in $registryName. To delete them too: az acr repository delete --name $registryName --repository oba-mbta-maglev"
    }
    return
}

if (-not $Image) {
    if ($WhatIf) {
        $Image = 'oba-mbta-maglev:what-if'
    }
    else {
        $build = & (Join-Path $PSScriptRoot 'Build-MaglevImage.ps1')
        $Image = Push-BundleImage -RegistryName $registryName -LocalImage $build.Image
    }
}

$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')

# First time only: the identity and its right to pull, before the app that
# needs them. A new right can take a minute to be honoured by the registry.
if (-not $principalId -and -not $WhatIf) {
    Write-Host "Creating $identityName with the right to pull from $registryName..."
    $firstPass = New-ParameterFile @{ namePrefix = $NamePrefix; environmentSuffix = $EnvironmentSuffix }
    try {
        Invoke-Az deployment group create --resource-group $ResourceGroup --name "oba-mbta-maglev-test-identity-$stamp" `
            --template-file $template --parameters "@$firstPass" | Out-Null
    }
    finally { Remove-Item $firstPass -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 60
}

$parameterFile = New-ParameterFile @{
    namePrefix        = $NamePrefix
    environmentSuffix = $EnvironmentSuffix
    image             = $Image
    revisionSuffix    = 'd' + $stamp
    minReplicas       = $MinReplicas
    maxReplicas       = $MaxReplicas
    sleepAfterSeconds = $SleepAfterSeconds
    containerCpu      = $Cpu
    containerMemory   = @{ '0.25' = '0.5Gi'; '0.5' = '1Gi'; '0.75' = '1.5Gi'; '1' = '2Gi' }[$Cpu]
    protectedApiKey   = if ($WhatIf) { 'what-if' } else { New-RandomPassword -Length 40 }
}
try {
    if ($WhatIf) {
        Invoke-Az deployment group what-if --resource-group $ResourceGroup --template-file $template --parameters "@$parameterFile"
        return
    }
    Write-Host "Deploying $appName with $Image..."
    $result = Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-maglev-test-$stamp" `
        --template-file $template --parameters "@$parameterFile" --query properties.outputs
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }

$url = "https://$($result.fqdn.value)"
$answering = Wait-ForApi -ApiUrl $url -TimeoutSeconds 300

[pscustomobject]@{
    Url         = $url
    Answering   = $answering
    Image       = $Image
    MinReplicas = $MinReplicas
    MaxReplicas = $MaxReplicas
    Cpu         = $Cpu
    # Adds it to the OneBusAway iPhone app as a region of its own. The name is
    # deliberately unlike the one Deploy.ps1 gives the real server.
    PhoneLink   = 'onebusaway://add-region?name=' + [uri]::EscapeDataString('Maglev trial MBTA') + '&oba-url=' + [uri]::EscapeDataString($url) +
        $(if ($TripPlannerUrl) { '&otp-graphql-url=' + [uri]::EscapeDataString($TripPlannerUrl) })
}
