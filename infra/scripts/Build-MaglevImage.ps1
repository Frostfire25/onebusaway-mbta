<#
.SYNOPSIS
  Downloads the current MBTA schedule feed and builds the Maglev test image
  with the feed and its database baked in. Runs entirely on this computer;
  nothing is pushed.

.DESCRIPTION
  The image is the published Maglev build named in infra/maglev/Dockerfile,
  plus the feed (with the short names from infra/image/route_short_names.py),
  the SQLite database Maglev builds from it, and infra/maglev/config.json.

.OUTPUTS
  An object describing the image: its local name and tag, and the feed it holds.

.EXAMPLE
  .\Build-MaglevImage.ps1
  .\Build-MaglevImage.ps1 -MaglevImage my-maglev:patched -MaglevLabel 91aa055-arrivalfix   # a Maglev build of your own
#>
[CmdletBinding()]
param(
    # Local repository name for the image.
    [string]$ImageName = 'oba-mbta-maglev',
    [string]$FeedUrl = 'https://cdn.mbta.com/MBTA_GTFS.zip',
    # Only with a -FeedUrl that is an archived copy of an earlier feed (the
    # MBTA lists them in https://cdn.mbta.com/archive/archived_feeds.txt): the
    # Last-Modified the feed had when it was current, so that the tag names
    # the feed as the Java image's tag does. The archive's own date is when it
    # was archived.
    [string]$FeedLastModified,
    # A Maglev image to build on in place of the one pinned in the Dockerfile.
    [string]$MaglevImage,
    # Names that build in the tag. Required with -MaglevImage.
    [string]$MaglevLabel
)

$ErrorActionPreference = 'Stop'
$infraDir = Split-Path $PSScriptRoot -Parent
$imageDir = Join-Path $infraDir 'maglev'
$shortNamesDir = Join-Path $infraDir 'image'
$zipPath = Join-Path $imageDir 'mbta_gtfs.zip'
$dockerfile = Join-Path $imageDir 'Dockerfile'

if ($MaglevImage -and -not $MaglevLabel) { throw 'Give -MaglevLabel with -MaglevImage, so the tag says which Maglev build the image holds.' }
if (-not $MaglevImage) {
    # The pinned build: the first seven characters of its commit name it.
    $pin = Get-Content $dockerfile | Where-Object { $_ -match '^ARG MAGLEV_IMAGE=.*:sha-([0-9a-f]{7})[0-9a-f]*@sha256:' } | Select-Object -First 1
    if (-not $pin) { throw 'infra/maglev/Dockerfile does not pin MAGLEV_IMAGE to a commit tag and digest.' }
    $null = $pin -match ':sha-([0-9a-f]{7})'
    $MaglevLabel = $Matches[1]
}
if ($MaglevLabel -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { throw "-MaglevLabel '$MaglevLabel' cannot be used in an image tag." }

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
if ($FeedLastModified) { $lastModifiedText = $FeedLastModified }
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

# The tag names the feed, the Maglev build and the recipe: the last part is a
# fingerprint of infra/maglev (except the feed) and of the short-name rule, as
# Build-BundleImage.ps1 does for the Java image.
$recipeFiles = @(Get-ChildItem $imageDir -Recurse -File -Force | Where-Object { $_.FullName -ne $zipPath } | Sort-Object FullName) +
    @(Get-Item (Join-Path $shortNamesDir 'route_short_names.py'))
$hasher = [System.Security.Cryptography.SHA256]::Create()
try {
    $recipeText = ($recipeFiles | ForEach-Object {
            $bytes = [System.IO.File]::ReadAllBytes($_.FullName)
            # Line endings differ between checkouts and must not change the tag.
            $content = [System.Text.Encoding]::UTF8.GetString($bytes).Replace("`r`n", "`n")
            $_.FullName.Substring($infraDir.Length).Replace('\', '/') + "`n" + $content
        }) -join "`n"
    $recipe = -join ($hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($recipeText)) | Select-Object -First 4 | ForEach-Object { $_.ToString('x2') })
}
finally { $hasher.Dispose() }

$tag = 'feed-' + $lastModified.ToString('yyyyMMddTHHmmssZ') + "-$MaglevLabel-$recipe"
$image = "${ImageName}:$tag"

Write-Host "Building $image (feed $($feedInfo.feed_start_date) to $($feedInfo.feed_end_date))"
$buildArguments = @(
    'build',
    '--build-context', "shortnames=$shortNamesDir",
    '--build-arg', "FEED_LAST_MODIFIED=$lastModifiedText",
    '--build-arg', "FEED_START_DATE=$($feedInfo.feed_start_date)",
    '--build-arg', "FEED_END_DATE=$($feedInfo.feed_end_date)",
    '--build-arg', "FEED_VERSION=$($feedInfo.feed_version)",
    '--tag', $image
)
if ($MaglevImage) { $buildArguments += @('--build-arg', "MAGLEV_IMAGE=$MaglevImage") }
# docker reports progress on stderr, which Windows PowerShell would otherwise
# treat as a failure when output is redirected. The exit code decides.
$ErrorActionPreference = 'Continue'
& docker @buildArguments $imageDir
$buildExitCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($buildExitCode -ne 0) { throw "docker build failed (exit code $buildExitCode)." }

[pscustomobject]@{
    Image            = $image
    Tag              = $tag
    Maglev           = $MaglevLabel
    FeedLastModified = $lastModifiedText
    FeedStartDate    = $feedInfo.feed_start_date
    FeedEndDate      = $feedInfo.feed_end_date
    FeedVersion      = $feedInfo.feed_version
}
