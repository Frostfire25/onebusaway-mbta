<#
.SYNOPSIS
  Downloads the current MBTA schedule feed and builds the API server image with
  the bundle baked in. Runs entirely on this computer; nothing is pushed.

.OUTPUTS
  An object describing the image: its local name and tag, and the feed it holds.

.EXAMPLE
  .\Build-BundleImage.ps1
#>
[CmdletBinding()]
param(
    # Local repository name for the image.
    [string]$ImageName = 'oba-mbta-api',
    [string]$FeedUrl = 'https://cdn.mbta.com/MBTA_GTFS.zip',
    [string]$ObaImageTag = '2.7.3-v1.0.0'
)

$ErrorActionPreference = 'Stop'
$imageDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'image'
$zipPath = Join-Path $imageDir 'mbta_gtfs.zip'

Write-Host "Downloading $FeedUrl"
$headerFile = [System.IO.Path]::GetTempFileName()
try {
    & curl.exe --silent --show-error --fail --location --dump-header $headerFile --output $zipPath $FeedUrl
    if ($LASTEXITCODE -ne 0) { throw "Feed download failed (curl exit code $LASTEXITCODE)." }
    $lastModifiedLine = Get-Content $headerFile | Where-Object { $_ -match '^last-modified:\s*(.+)$' } | Select-Object -Last 1
}
finally { Remove-Item $headerFile -Force -ErrorAction SilentlyContinue }
if (-not $lastModifiedLine) { throw 'The feed server sent no Last-Modified header.' }
$null = $lastModifiedLine -match '^last-modified:\s*(.+)$'
$lastModifiedText = $Matches[1].Trim()
$lastModified = [DateTimeOffset]::Parse($lastModifiedText, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()

# feed_info.txt says which service dates the feed covers.
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    $entry = $zip.GetEntry('feed_info.txt')
    if (-not $entry) { throw 'The feed has no feed_info.txt.' }
    $reader = New-Object System.IO.StreamReader($entry.Open())
    try { $feedInfo = $reader.ReadToEnd() | ConvertFrom-Csv | Select-Object -First 1 } finally { $reader.Dispose() }
}
finally { $zip.Dispose() }
foreach ($field in 'feed_start_date', 'feed_end_date') {
    if ($feedInfo.$field -notmatch '^\d{8}$') { throw "feed_info.txt has no usable $field." }
}

$tag = 'feed-' + $lastModified.ToString('yyyyMMddTHHmmssZ')
$image = "${ImageName}:$tag"

Write-Host "Building $image (feed $($feedInfo.feed_start_date) to $($feedInfo.feed_end_date))"
# docker reports progress on stderr, which Windows PowerShell would otherwise
# treat as a failure when output is redirected. The exit code decides.
$ErrorActionPreference = 'Continue'
& docker build `
    --build-arg "OBA_IMAGE_TAG=$ObaImageTag" `
    --build-arg "FEED_LAST_MODIFIED=$lastModifiedText" `
    --build-arg "FEED_START_DATE=$($feedInfo.feed_start_date)" `
    --build-arg "FEED_END_DATE=$($feedInfo.feed_end_date)" `
    --build-arg "FEED_VERSION=$($feedInfo.feed_version)" `
    --tag $image `
    $imageDir
$buildExitCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($buildExitCode -ne 0) { throw "docker build failed (exit code $buildExitCode)." }

[pscustomobject]@{
    Image            = $image
    Tag              = $tag
    FeedLastModified = $lastModifiedText
    FeedStartDate    = $feedInfo.feed_start_date
    FeedEndDate      = $feedInfo.feed_end_date
    FeedVersion      = $feedInfo.feed_version
}
