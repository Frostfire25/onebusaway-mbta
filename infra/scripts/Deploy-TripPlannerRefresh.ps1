<#
.SYNOPSIS
  Sets up the trip planner's daily schedule refresh in Azure: the job, the
  identity it runs as, and the alert. Touches nothing else. Needs no Docker.

.DESCRIPTION
  Two images are built in the registry itself when they are not there yet:
    oba-mbta-otp-base      the trip planner without a graph; the job adds
                           each new graph to it
    oba-mbta-otp-refresh   the job: that base plus the street extract, the
                           route short-name rule and otp-refresh/refresh.py
  Both are named after the trip planner's recipe, so a change to
  infra/otp/*.json, the Dockerfile or the short-name rule gives new images,
  and the job's next run rebuilds the graph with them.

  The street extract is infra/otp/work/graph/boston.osm.pbf, which
  Build-TripPlannerImage.ps1 makes (-RefreshMap for newer streets).

  Old trip planner images are removed by the job with a registry token that
  can read and delete in the repository oba-mbta-otp and nowhere else. This
  script makes the token and renews its password on every run; the password
  goes straight into the job as a secret and is not kept anywhere else.

.EXAMPLE
  .\Deploy-TripPlannerRefresh.ps1 -WhatIf       # shows what would change, creates nothing
  .\Deploy-TripPlannerRefresh.ps1 -NoSchedule   # the job exists but only runs when started by hand
  .\Deploy-TripPlannerRefresh.ps1               # daily at 08:30 UTC, alert on
  .\Start-TripPlannerRefresh.ps1                # run it now
#>
[CmdletBinding()]
param(
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$NamePrefix = 'oba-mbta',
    # Must match environmentSuffix in main.bicep.
    [string]$EnvironmentSuffix = '-v2',
    # Leave the job without a schedule, and its alert off.
    [switch]$NoSchedule,
    [switch]$WhatIf
)

. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'TripPlannerRecipe.ps1')

$infraDir = Split-Path $PSScriptRoot -Parent
$otpDir = Join-Path $infraDir 'otp'
$refreshDir = Join-Path $infraDir 'otp-refresh'
$shortNames = Join-Path $infraDir 'image\route_short_names.py'
$streets = Join-Path $otpDir 'work\graph\boston.osm.pbf'
$template = Join-Path $infraDir 'otp-refresh.bicep'
$jobName = "caj-$NamePrefix-otprefresh$EnvironmentSuffix"
$pruneName = 'otp-prune'
$tripPlannerRepository = 'oba-mbta-otp'

$registryName = (Invoke-Az acr list --resource-group $ResourceGroup --query '[0].name' -o tsv | Out-String).Trim()
if (-not $registryName) { throw "No container registry in $ResourceGroup. Run Deploy.ps1 first." }
$loginServer = (Invoke-Az acr show --name $registryName --query loginServer -o tsv | Out-String).Trim()

if (-not (Test-Path $streets)) { throw "No street extract at $streets. Run Build-TripPlannerImage.ps1 once to make it." }

$recipe = Get-TripPlannerRecipe
$baseImage = "oba-mbta-otp-base:$recipe"

# The job's image is named after the recipe and after everything else in it.
$hasher = [System.Security.Cryptography.SHA256]::Create()
try {
    $parts = @($recipe) + @('Dockerfile', 'refresh.py' | ForEach-Object {
            [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes((Join-Path $refreshDir $_))).Replace("`r`n", "`n") })
    $parts += (Get-FileHash $streets -Algorithm SHA256).Hash
    $jobFingerprint = -join ($hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($parts -join "`n")) | Select-Object -First 4 | ForEach-Object { $_.ToString('x2') })
}
finally { $hasher.Dispose() }
$refreshImage = "oba-mbta-otp-refresh:$recipe-$jobFingerprint"

function Test-RegistryImage {
    param([string]$Image)
    $repository, $tag = $Image -split ':'
    $repositories = @(Invoke-Az acr repository list --name $registryName -o tsv)
    if ($repositories -notcontains $repository) { return $false }
    return @(Invoke-Az acr repository show-tags --name $registryName --repository $repository -o tsv) -contains $tag
}

# Builds in the registry from a folder holding only what the image needs.
function Build-InRegistry {
    param([string]$Image, [string[]]$Files, [string[]]$BuildArguments)
    $context = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-build-{0}" -f [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force $context | Out-Null
    try {
        Copy-Item $Files $context
        Write-Host "Building $Image in the registry"
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { & (Get-AzCli) acr build --registry $registryName --image $Image @BuildArguments $context 2>&1 | ForEach-Object { Write-Host "$_" -ForegroundColor DarkGray } }
        finally { $ErrorActionPreference = $previous }
        if ($LASTEXITCODE -ne 0) { throw "Building $Image failed (exit code $LASTEXITCODE)." }
    }
    finally { Remove-Item $context -Recurse -Force -ErrorAction SilentlyContinue }
}

$prunePassword = ''
if (-not $WhatIf) {
    if (-not (Test-RegistryImage $baseImage)) {
        Build-InRegistry -Image $baseImage -BuildArguments '--target', 'base' `
            -Files (Join-Path $otpDir 'Dockerfile'), (Join-Path $otpDir 'otp-config.json'), (Join-Path $otpDir 'router-config.json')
    }
    if (-not (Test-RegistryImage $refreshImage)) {
        Build-InRegistry -Image $refreshImage -BuildArguments '--build-arg', "BASE_IMAGE=$loginServer/$baseImage" `
            -Files (Join-Path $refreshDir 'Dockerfile'), (Join-Path $refreshDir 'refresh.py'), $shortNames, $streets
    }

    # The token that lets the job remove old trip planner images, and only those.
    $scopeMaps = @(Invoke-Az acr scope-map list --registry $registryName --query '[].name' -o tsv)
    if ($scopeMaps -notcontains $pruneName) {
        Invoke-Az acr scope-map create --registry $registryName --name $pruneName `
            --repository $tripPlannerRepository content/read metadata/read content/delete `
            --description 'Read and delete trip planner images; used by the daily refresh job.' -o none
    }
    $tokens = @(Invoke-Az acr token list --registry $registryName --query '[].name' -o tsv)
    if ($tokens -notcontains $pruneName) {
        Invoke-Az acr token create --registry $registryName --name $pruneName --scope-map $pruneName --no-passwords true -o none
    }
    $prunePassword = (Invoke-Az acr token credential generate --registry $registryName --name $pruneName --password1 --query 'passwords[0].value' -o tsv | Out-String).Trim()
    if (-not $prunePassword) { throw 'The registry gave no password for the token.' }

    # A job cannot change between scheduled and started-by-hand; it holds
    # nothing, so it is removed and made again.
    $wanted = if ($NoSchedule) { 'Manual' } else { 'Schedule' }
    $existing = (Invoke-Az containerapp job list --resource-group $ResourceGroup --query "[?name=='$jobName'].properties.configuration.triggerType" -o tsv | Out-String).Trim()
    if ($existing -and $existing -ne $wanted) {
        Write-Host "Replacing the job: it was $existing and is to be $wanted"
        Invoke-Az containerapp job delete --resource-group $ResourceGroup --name $jobName --yes -o none
    }
}

$parameters = @{
    namePrefix        = $NamePrefix
    environmentSuffix = $EnvironmentSuffix
    refreshImage      = $refreshImage
    baseImage         = $baseImage
    recipe            = $recipe
    pruneUser         = $pruneName
    prunePassword     = $prunePassword
}
if ($NoSchedule) { $parameters.schedule = '' }
$parameterFile = New-ParameterFile $parameters
try {
    if ($WhatIf) {
        Invoke-Az deployment group what-if --resource-group $ResourceGroup --template-file $template --parameters "@$parameterFile"
        return
    }
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
    $deploy = { Invoke-AzJson deployment group create --resource-group $ResourceGroup --name "oba-mbta-otp-refresh-$stamp" `
            --template-file $template --parameters "@$parameterFile" --query properties.outputs }
    try { $result = & $deploy }
    catch {
        # The first time, Azure checks that the job can pull its image before
        # the identity's new right on the registry has taken effect.
        Write-Host 'The deployment failed; waiting two minutes for new role assignments to take effect, then trying once more'
        Start-Sleep -Seconds 120
        $result = & $deploy
    }
}
finally { Remove-Item $parameterFile -Force -ErrorAction SilentlyContinue }

[pscustomobject]@{
    Job       = $result.jobName.value
    Identity  = $result.identityName.value
    Image     = $refreshImage
    BaseImage = $baseImage
    Recipe    = $recipe
    Schedule  = if ($NoSchedule) { 'none; start it with Start-TripPlannerRefresh.ps1' } else { 'daily at 08:30 UTC' }
}
