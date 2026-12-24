<#
.SYNOPSIS
  Builds the trip planner image: OpenTripPlanner with a graph made from the
  current MBTA schedule and the streets of the MBTA service area. Runs
  entirely on this computer; nothing is pushed.

.DESCRIPTION
  Needs Docker Desktop with about 5 GB of memory free for the graph build.
  Routes the MBTA publishes without a short name (subway, commuter rail,
  ferries) are given one first by infra/image/route_short_names.py, so trip
  plans say "Red" where they would say nothing. Street data is OpenStreetMap
  for Massachusetts and Rhode Island (the Providence line), reduced to roads,
  paths and platforms and cropped to the area the MBTA serves. Downloads are
  kept in infra/otp/work and reused; pass -RefreshMap to fetch the street data
  again.

  -GraphFromImage skips all of that and takes the graph, and so the schedule,
  from a trip planner image built earlier. Use it when only the configuration
  (otp-config.json, router-config.json) has changed.

  In Azure the daily refresh job does the same without this computer; see
  Deploy-TripPlannerRefresh.ps1.

.OUTPUTS
  An object describing the image: its local name and tag, and the feed it holds.

.EXAMPLE
  .\Build-TripPlannerImage.ps1
  .\Build-TripPlannerImage.ps1 -GraphFromImage oba-mbta-otp:feed-20261127T215729Z
#>
[CmdletBinding()]
param(
    [string]$ImageName = 'oba-mbta-otp',
    [string]$FeedUrl = 'https://cdn.mbta.com/MBTA_GTFS.zip',
    [string]$OtpImageTag = '2.10.0',
    # min_lon,min_lat,max_lon,max_lat: every MBTA stop with a margin.
    [string]$BoundingBox = '-71.95,41.50,-70.15,42.90',
    # An image on this computer, or its full name in the registry after "az acr login".
    [string]$GraphFromImage,
    [switch]$RefreshMap
)

. (Join-Path $PSScriptRoot 'Common.ps1')
. (Join-Path $PSScriptRoot 'TripPlannerRecipe.ps1')

$otpDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'otp'
$shortNamesDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'image'
$srcDir = Join-Path $otpDir 'work\src'
$graphDir = Join-Path $otpDir 'work\graph'
New-Item -ItemType Directory -Force $srcDir, $graphDir | Out-Null
$graphPath = Join-Path $graphDir 'graph.obj'

if ($GraphFromImage) {
    # --- Graph from an earlier image ----------------------------------------
    Write-Host "Taking the graph from $GraphFromImage"
    $labelText = & docker image inspect $GraphFromImage --format '{{json .Config.Labels}}' | Out-String
    if ($LASTEXITCODE -ne 0) { throw "No image $GraphFromImage on this computer. Pull it first, or give its full registry name." }
    $labels = $labelText | ConvertFrom-Json
    $lastModifiedText = $labels.'org.onebusaway.mbta.feed-last-modified'
    if (-not $lastModifiedText -or $lastModifiedText -eq 'unknown') { throw "$GraphFromImage does not say which feed it holds." }
    # The tag this build gives says the graph has the route short names.
    if ($labels.'org.onebusaway.mbta.route-short-names' -ne 'yes') { throw "The graph in $GraphFromImage was built without route short names. Build from the feed instead (leave -GraphFromImage out)." }
    $feedInfo = [pscustomobject]@{
        feed_start_date = $labels.'org.onebusaway.mbta.feed-start-date'
        feed_end_date   = $labels.'org.onebusaway.mbta.feed-end-date'
    }
    if (-not $feedInfo.feed_start_date) { $feedInfo.feed_start_date = 'unknown' }

    Remove-Item $graphPath -Force -ErrorAction SilentlyContinue
    $container = (& docker create $GraphFromImage | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $container) { throw "Could not open $GraphFromImage." }
    try { Invoke-Docker cp "${container}:/var/opentripplanner/graph.obj" $graphPath }
    finally { & docker rm $container | Out-Null }
    if (-not (Test-Path $graphPath)) { throw "$GraphFromImage holds no graph.obj." }
}
else {
    function Get-File {
        param([string]$Url, [string]$Path, [string]$HeaderFile)
        $arguments = @('--silent', '--show-error', '--fail', '--location', '--output', $Path)
        if ($HeaderFile) { $arguments += @('--dump-header', $HeaderFile) }
        & curl.exe @arguments $Url
        if ($LASTEXITCODE -ne 0) { throw "Download failed (curl exit code $LASTEXITCODE): $Url" }
    }

    # --- Schedule -----------------------------------------------------------
    # OpenTripPlanner only recognises a schedule file with "gtfs" in its name.
    $zipPath = Join-Path $graphDir 'mbta.gtfs.zip'
    Write-Host "Downloading $FeedUrl"
    $headerFile = [System.IO.Path]::GetTempFileName()
    try {
        Get-File -Url $FeedUrl -Path $zipPath -HeaderFile $headerFile
        $lastModifiedLine = Get-Content $headerFile | Where-Object { $_ -match '^last-modified:\s*(.+)$' } | Select-Object -Last 1
    }
    finally { Remove-Item $headerFile -Force -ErrorAction SilentlyContinue }
    if (-not $lastModifiedLine) { throw 'The feed server sent no Last-Modified header.' }
    $null = $lastModifiedLine -match '^last-modified:\s*(.+)$'
    $lastModifiedText = $Matches[1].Trim()

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $reader = New-Object System.IO.StreamReader($zip.GetEntry('feed_info.txt').Open())
        try { $feedInfo = $reader.ReadToEnd() | ConvertFrom-Csv | Select-Object -First 1 } finally { $reader.Dispose() }
    }
    finally { $zip.Dispose() }

    # --- Route short names --------------------------------------------------
    # Rewrites routes.txt inside the zip; stops the build if a new name
    # clashes with another route's.
    Write-Host 'Giving a short name to the routes that have none'
    Invoke-Docker run --rm -v "${graphDir}:/feed" -v "${shortNamesDir}:/rule:ro" python:3-alpine `
        python /rule/route_short_names.py /feed/mbta.gtfs.zip

    # --- Streets ------------------------------------------------------------
    $osmPath = Join-Path $graphDir 'boston.osm.pbf'
    if ($RefreshMap -or -not (Test-Path $osmPath)) {
        foreach ($state in 'massachusetts', 'rhode-island') {
            Write-Host "Downloading OpenStreetMap data for $state"
            Get-File -Url "https://download.geofabrik.de/north-america/us/$state-latest.osm.pbf" -Path (Join-Path $srcDir "$state-latest.osm.pbf")
        }
        Write-Host 'Reducing the street data to the MBTA area'
        # The filter is the one OpenTripPlanner's documentation recommends.
        $filter = 'w/highway wa/public_transport=platform wa/railway=platform w/park_ride=yes r/type=restriction r/type=route'
        $script = 'set -e; apt-get update -qq >/dev/null; apt-get install -y -qq osmium-tool >/dev/null 2>&1; cd /src; ' +
            "osmium tags-filter massachusetts-latest.osm.pbf $filter -o ma.osm.pbf -f pbf,add_metadata=false --overwrite; " +
            "osmium tags-filter rhode-island-latest.osm.pbf $filter -o ri.osm.pbf -f pbf,add_metadata=false --overwrite; " +
            'osmium merge ma.osm.pbf ri.osm.pbf -o merged.osm.pbf --overwrite; ' +
            "osmium extract --strategy complete_ways --bbox $BoundingBox merged.osm.pbf -o /out/boston.osm.pbf --overwrite; " +
            'rm ma.osm.pbf ri.osm.pbf merged.osm.pbf'
        Invoke-Docker run --rm -v "${srcDir}:/src" -v "${graphDir}:/out" debian:stable-slim bash -c $script
    }

    # --- Graph --------------------------------------------------------------
    Copy-Item (Join-Path $otpDir 'otp-config.json') $graphDir -Force
    Remove-Item $graphPath -Force -ErrorAction SilentlyContinue
    Write-Host 'Building the graph (about three minutes)'
    Invoke-Docker run --rm -e 'JAVA_TOOL_OPTIONS=-Xmx6g' -v "${graphDir}:/var/opentripplanner" `
        "docker.io/opentripplanner/opentripplanner:$OtpImageTag" --build --save
    if (-not (Test-Path $graphPath)) { throw 'The graph build finished without writing graph.obj.' }
}

# --- Image ------------------------------------------------------------------
$lastModified = [DateTimeOffset]::Parse($lastModifiedText, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()

# The tag names the feed and the recipe; see TripPlannerRecipe.ps1.
$recipe = Get-TripPlannerRecipe

$tag = 'feed-' + $lastModified.ToString('yyyyMMddTHHmmssZ') + "-$recipe"
$image = "${ImageName}:$tag"
Write-Host "Building $image (schedule $($feedInfo.feed_start_date) to $($feedInfo.feed_end_date))"
Invoke-Docker build `
    --build-arg "OTP_IMAGE_TAG=$OtpImageTag" `
    --build-arg "FEED_LAST_MODIFIED=$lastModifiedText" `
    --build-arg "FEED_START_DATE=$($feedInfo.feed_start_date)" `
    --build-arg "FEED_END_DATE=$($feedInfo.feed_end_date)" `
    --tag $image `
    $otpDir

[pscustomobject]@{
    Image            = $image
    Tag              = $tag
    FeedLastModified = $lastModifiedText
    FeedStartDate    = $feedInfo.feed_start_date
    FeedEndDate      = $feedInfo.feed_end_date
}
