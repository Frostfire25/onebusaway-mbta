<#
.SYNOPSIS
  Builds the Maglev image: Maglev set to read the MBTA's schedule from its
  address and keep it up to date by itself, with the feed that is current now
  already imported. Runs entirely on this computer; nothing is pushed.

.DESCRIPTION
  Two builds. First Maglev itself, from the source commit named below, because
  the route-short-name-fallback setting in infra/maglev/config.json is not in
  a published Maglev image. That build is kept on this computer as
  oba-mbta-maglev-base:<commit> and reused. Then infra/maglev/Dockerfile, which
  runs that Maglev once so that it downloads and imports the feed, and keeps
  the database.

  The feed is also downloaded here, only to learn which feed it is: the tag and
  labels name it, and the image build fails if Maglev imported a different one
  (the MBTA published in between; run this again).

  The image's database saves a start from importing the feed only until the
  MBTA publishes a newer one. See docs/maglev-self-updating-schedule.md.

.OUTPUTS
  An object describing the image: its local name and tag, and the feed it holds.

.EXAMPLE
  .\Build-MaglevImage.ps1
  .\Build-MaglevImage.ps1 -MaglevCommit <commit>                                 # another Maglev commit of the same repository
  .\Build-MaglevImage.ps1 -MaglevImage my-maglev:patched -MaglevLabel 7ef1f03-x   # a Maglev image you built yourself
#>
[CmdletBinding()]
param(
    # Local repository name for the image.
    [string]$ImageName = 'oba-mbta-maglev',
    # Where Maglev's source comes from. It must have the route-short-name-fallback
    # setting, which upstream Maglev did not have on 2026-12-04.
    [string]$MaglevRepository = 'https://github.com/Frostfire25/maglev.git',
    [string]$MaglevCommit = '7ef1f0362fcb214505c7c6b293b0ccc8e7dc2049',
    # A Maglev image to build on in place of building that commit.
    [string]$MaglevImage,
    # Names that build in the tag. Required with -MaglevImage.
    [string]$MaglevLabel
)

$ErrorActionPreference = 'Stop'
$infraDir = Split-Path $PSScriptRoot -Parent
$imageDir = Join-Path $infraDir 'maglev'

# The one place the feed's address is written down is the configuration Maglev runs with.
$feedUrl = (Get-Content (Join-Path $imageDir 'config.json') -Raw | ConvertFrom-Json).'gtfs-static-feeds'[0].url
if ($feedUrl -notmatch '^https?://') { throw "infra/maglev/config.json gives the feed as '$feedUrl'. It has to be an address: Maglev checks for a new feed only when it downloads one." }

if ($MaglevImage -and -not $MaglevLabel) { throw 'Give -MaglevLabel with -MaglevImage, so the tag says which Maglev build the image holds.' }
if (-not $MaglevImage) {
    if ($MaglevCommit -notmatch '^[0-9a-f]{40}$') { throw '-MaglevCommit must be a full 40-character commit ID, so that the build cannot move.' }
    $MaglevLabel = $MaglevCommit.Substring(0, 7)
}
if ($MaglevLabel -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]*$') { throw "-MaglevLabel '$MaglevLabel' cannot be used in an image tag." }

# docker reports progress on stderr, which Windows PowerShell would otherwise
# treat as a failure when output is redirected. The exit code decides.
function Invoke-DockerBuild {
    param([string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & docker build @Arguments | Out-Host; $exitCode = $LASTEXITCODE }
    finally { $ErrorActionPreference = $previous }
    if ($exitCode -ne 0) { throw "docker build failed (exit code $exitCode). Is Docker Desktop running?" }
}

if (-not $MaglevImage) {
    $MaglevImage = "$ImageName-base:$MaglevLabel"
    $ErrorActionPreference = 'Continue'
    & docker image inspect $MaglevImage --format '{{.Id}}' 2>$null | Out-Null
    $haveBase = $LASTEXITCODE -eq 0
    $ErrorActionPreference = 'Stop'
    if ($haveBase) { Write-Host "Using $MaglevImage, built earlier on this computer" }
    else {
        Write-Host "Building Maglev $MaglevLabel from $MaglevRepository"
        Invoke-DockerBuild @('--build-arg', "GIT_COMMIT=$MaglevCommit", '--build-arg', "VERSION=$MaglevLabel", '--tag', $MaglevImage, "$MaglevRepository#$MaglevCommit")
    }
}

Write-Host "Downloading $feedUrl"
$zipPath = [System.IO.Path]::GetTempFileName()
$headerFile = [System.IO.Path]::GetTempFileName()
try {
    & curl.exe --silent --show-error --fail --location --dump-header $headerFile --output $zipPath $feedUrl
    if ($LASTEXITCODE -ne 0) { throw "Feed download failed (curl exit code $LASTEXITCODE)." }
    $lastModifiedLine = Get-Content $headerFile | Where-Object { $_ -match '^last-modified:\s*(.+)$' } | Select-Object -Last 1
    if (-not $lastModifiedLine) { throw 'The feed server sent no Last-Modified header.' }
    $null = $lastModifiedLine -match '^last-modified:\s*(.+)$'
    $lastModifiedText = $Matches[1].Trim()
    $lastModified = [DateTimeOffset]::Parse($lastModifiedText, [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
    $feedSha256 = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()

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
}
finally { Remove-Item $headerFile, $zipPath -Force -ErrorAction SilentlyContinue }
foreach ($field in 'feed_start_date', 'feed_end_date') {
    if ($feedInfo.$field -notmatch '^\d{8}$') { throw "feed_info.txt has no usable $field." }
}

# The tag names the feed in the image's database, the Maglev build and the
# recipe: the last part is a fingerprint of infra/maglev, as
# Build-BundleImage.ps1 does for the Java image.
$recipeFiles = Get-ChildItem $imageDir -Recurse -File -Force | Where-Object { $_.Name -ne 'mbta_gtfs.zip' } | Sort-Object FullName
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

Write-Host "Building $image (feed $($feedInfo.feed_start_date) to $($feedInfo.feed_end_date)); Maglev imports the feed during the build, which takes a few minutes"
Invoke-DockerBuild @(
    '--build-arg', "MAGLEV_IMAGE=$MaglevImage",
    '--build-arg', "FEED_SHA256=$feedSha256",
    '--build-arg', "FEED_LAST_MODIFIED=$lastModifiedText",
    '--build-arg', "FEED_START_DATE=$($feedInfo.feed_start_date)",
    '--build-arg', "FEED_END_DATE=$($feedInfo.feed_end_date)",
    '--build-arg', "FEED_VERSION=$($feedInfo.feed_version)",
    '--tag', $image,
    $imageDir
)

[pscustomobject]@{
    Image            = $image
    Tag              = $tag
    Maglev           = $MaglevLabel
    FeedLastModified = $lastModifiedText
    FeedStartDate    = $feedInfo.feed_start_date
    FeedEndDate      = $feedInfo.feed_end_date
    FeedVersion      = $feedInfo.feed_version
    FeedSha256       = $feedSha256
}