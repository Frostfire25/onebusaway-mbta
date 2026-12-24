# The trip planner's recipe, as eight hex digits. Dot-source this file.
#
# Every trip planner image is tagged feed-<when the feed was published>-<recipe>.
# The recipe is a fingerprint of the files that decide what a graph and an
# image made from a given feed look like: the Dockerfile, the two
# configuration files and the route short-name rule. Change any of them and
# the tag changes, so the daily refresh job rebuilds even though the feed is
# the same, and the image it replaces stays in the registry to go back to.

function Get-TripPlannerRecipe {
    $infraDir = Split-Path $PSScriptRoot -Parent
    $names = 'otp/Dockerfile', 'otp/.dockerignore', 'otp/otp-config.json', 'otp/router-config.json', 'image/route_short_names.py'
    $hasher = [System.Security.Cryptography.SHA256]::Create()
    try {
        $text = ($names | ForEach-Object {
                $bytes = [System.IO.File]::ReadAllBytes((Join-Path $infraDir $_))
                # Line endings differ between checkouts and must not change the tag.
                $_ + "`n" + [System.Text.Encoding]::UTF8.GetString($bytes).Replace("`r`n", "`n")
            }) -join "`n"
        return -join ($hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text)) | Select-Object -First 4 | ForEach-Object { $_.ToString('x2') })
    }
    finally { $hasher.Dispose() }
}
