<#
.SYNOPSIS
  Runs the trip planner's schedule refresh job now, waits for it, and shows
  what it did.

.DESCRIPTION
  Without options the run is the same as the daily one: it does nothing when
  the MBTA has published no new feed.
    -Force    rebuild the graph and publish it although feed and recipe are
              unchanged, for instance after the job's image got newer streets
    -Measure  build and check a graph and report time and memory; nothing is
              published and the trip planner is not touched
    -RehearsePutBack
              proves the way back: a forced run that switches the trip planner
              to a fresh image, treats the check that follows as failed, and
              puts the image it had back. It ends as a failed run on purpose,
              so the alert emails, and clears with the next ordinary run.

.EXAMPLE
  .\Start-TripPlannerRefresh.ps1
  .\Start-TripPlannerRefresh.ps1 -Force
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$Measure,
    [switch]$RehearsePutBack,
    # Start nothing; show what this earlier run did (its name is in the job's
    # execution history).
    [string]$Show,
    # Start it and return at once.
    [switch]$NoWait,
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$JobName = 'caj-oba-mbta-otprefresh-v2',
    [string]$Workspace = 'log-oba-mbta'
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$apiVersion = '2025-01-01'
$job = Invoke-AzJson containerapp job show --resource-group $ResourceGroup --name $JobName
$url = "https://management.azure.com$($job.id)"

# An option is passed as an argument to the job's script. Azure wants the
# whole container described again for such a run.
$startArguments = @('rest', '--method', 'post', '--url', "$url/start?api-version=$apiVersion")
$bodyFile = $null
$option = if ($Measure) { 'measure' } elseif ($RehearsePutBack) { 'rehearse-put-back' } elseif ($Force) { 'force' } else { $null }
if ($option) {
    $container = $job.properties.template.containers[0]
    $body = @{ containers = @(@{
                name = $container.name; image = $container.image; args = @($option)
                env = @($container.env); resources = @{ cpu = $container.resources.cpu; memory = $container.resources.memory }
            })
    }
    $bodyFile = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-start-{0}.json" -f [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($bodyFile, ($body | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    $startArguments += @('--body', "@$bodyFile")
}
if ($Show) { $execution = [pscustomobject]@{ name = $Show } }
else {
    try { $execution = Invoke-AzJson @startArguments }
    finally { if ($bodyFile) { Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue } }
    Write-Host "Started $($execution.name)"
    if ($NoWait) { return $execution.name }
}

$started = Get-Date
do {
    if (-not $Show) { Start-Sleep -Seconds 20 }
    $state = Invoke-AzJson rest --method get --url "$url/executions/$($execution.name)?api-version=$apiVersion"
    Write-Host ("  {0:mm\:ss} {1}" -f ((Get-Date) - $started), $state.properties.status)
} while ($state.properties.status -in 'Running', 'Processing', 'Unknown')

# The job's output reaches the log workspace a few minutes after it is written.
$workspaceId = (Invoke-Az resource show --resource-group $ResourceGroup --name $Workspace `
        --resource-type Microsoft.OperationalInsights/workspaces --query properties.customerId -o tsv | Out-String).Trim()
$query = "ContainerAppConsoleLogs_CL | where TimeGenerated > ago(2d) | where ContainerGroupName_s startswith '$($execution.name)' | project TimeGenerated, Log_s | order by TimeGenerated asc"
$queryFile = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-log-{0}.json" -f [guid]::NewGuid().ToString('N'))
[System.IO.File]::WriteAllText($queryFile, (@{ query = $query } | ConvertTo-Json -Compress))
try {
    $deadline = (Get-Date).AddMinutes(8)
    do {
        if (-not $Show) { Start-Sleep -Seconds 30 }
        $rows = @((Invoke-AzJson rest --method post --url "https://api.loganalytics.io/v1/workspaces/$workspaceId/query" `
                    --resource https://api.loganalytics.io --headers 'Content-Type=application/json' --body "@$queryFile").tables[0].rows)
        $statusLine = $rows | ForEach-Object { "$($_[1])" } | Where-Object { $_ -match '^OTP_REFRESH_(STATUS|MEASURE) (\{.*\})$' } | Select-Object -Last 1
    } until ($statusLine -or $Show -or (Get-Date) -gt $deadline)
}
finally { Remove-Item $queryFile -Force -ErrorAction SilentlyContinue }

foreach ($row in $rows) { Write-Host "  $($row[1])" -ForegroundColor DarkGray }
if (-not $statusLine) { throw "The run ended as $($state.properties.status) but its last line has not reached the log yet. Look again in a few minutes: .\Start-TripPlannerRefresh.ps1 -Show $($execution.name)" }
$null = $statusLine -match '^OTP_REFRESH_(STATUS|MEASURE) (\{.*\})$'
$status = $Matches[2] | ConvertFrom-Json
$status | Add-Member -NotePropertyName execution -NotePropertyValue $execution.name
# Azure records no end time for a run that failed; the log's last line stands in.
$ended = if ($state.properties.endTime) { [datetime]$state.properties.endTime } else { [datetime]$rows[-1][0] }
$status | Add-Member -NotePropertyName seconds -NotePropertyValue ([int]($ended.ToUniversalTime() - ([datetime]$state.properties.startTime).ToUniversalTime()).TotalSeconds)
$status
