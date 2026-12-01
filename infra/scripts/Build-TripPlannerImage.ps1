<#
.SYNOPSIS
  Builds the trip planner image: OpenTripPlanner with a graph made from the
  current MBTA schedule and the streets of the MBTA service area. Runs
  entirely on this computer; nothing is pushed.

.DESCRIPTION
  Needs Docker Desktop with about 5 GB of memory free for the graph build.
  Street data is OpenStreetMap for Massachusetts and Rhode Island (the
  Providence line), reduced to roads, paths and platforms and cropped to the
  area the MBTA serves. Downloads are kept in infra/otp/work and reused;
  pass -RefreshMap to fetch the street data again.

.OUTPUTS
  An object describing the image: its local name and tag, and the feed it holds.
#>
[CmdletBinding()]
param(
    [string]$ImageName = 'oba-mbta-otp',
    [string]$FeedUrl = 'https://cdn.mbta.com/MBTA_GTFS.zip',
    [string]$OtpImageTag = '2.10.0',
    # min_lon,min_lat,max_lon,max_lat: every MBTA stop with a margin.
    [string]$BoundingBox = '-71.95,41.50,-70.15,42.90',
    [switch]$RefreshMap
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$otpDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'otp'
$srcDir = Join-Path $otpDir 'work\src'
$graphDir = Join-Path $otpDir 'work\graph'
New-Item -ItemType Directory -Force $srcDir, $graphDir | Out-Null

function Get-File {
    param([string]$Url, [string]$Path, [string]$HeaderFile)
    $arguments = @('--silent', '--show-error', '--fail', '--location', '--output', $Path)
    if ($HeaderFile) { $arguments += @('--dump-header', $HeaderFile) }
    & curl.exe @arguments $Url
    if ($LASTEXITCODE -ne 0) { throw "Download failed (curl exit code $LASTEXITCODE): $Url" }
}

# --- Schedule ---------------------------------------------------------------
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
$lastModified = [DateTimeOffset]::Parse($lastModifiedText, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $reader = New-Object System.IO.StreamReader($zip.GetEntry('feed_info.txt').Open())
    try { $feedInfo = $reader.ReadToEnd() | ConvertFrom-Csv | Select-Object -First 1 } finally { $reader.Dispose() }
}
finally { $zip.Dispose() }

# --- Streets ----------------------------------------------------------------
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

# --- Graph ------------------------------------------------------------------
Copy-Item (Join-Path $otpDir 'otp-config.json') $graphDir -Force
Remove-Item (Join-Path $graphDir 'graph.obj') -Force -ErrorAction SilentlyContinue
Write-Host 'Building the graph (about three minutes)'
Invoke-Docker run --rm -e 'JAVA_TOOL_OPTIONS=-Xmx6g' -v "${graphDir}:/var/opentripplanner" `
    "docker.io/opentripplanner/opentripplanner:$OtpImageTag" --build --save
if (-not (Test-Path (Join-Path $graphDir 'graph.obj'))) { throw 'The graph build finished without writing graph.obj.' }

# --- Image ------------------------------------------------------------------
$tag = 'feed-' + $lastModified.ToString('yyyyMMddTHHmmssZ')
$image = "${ImageName}:$tag"
Write-Host "Building $image (schedule $($feedInfo.feed_start_date) to $($feedInfo.feed_end_date))"
Invoke-Docker build `
    --build-arg "OTP_IMAGE_TAG=$OtpImageTag" `
    --build-arg "FEED_LAST_MODIFIED=$lastModifiedText" `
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
