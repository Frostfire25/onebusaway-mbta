<#
.SYNOPSIS
  Lists the trip planner's recent wakes from Azure's logs, with how long each
  part took. Reads logs only: it does not wake the trip planner.

.DESCRIPTION
  For each wake:
    Platform  seconds from Azure deciding to start a replica until the trip
              planner's first log line. Azure stamps its own events only to
              within a few seconds, so read this to the nearest five.
    Planner   seconds from that first line until the web server is running,
              from the trip planner's own clock.
  What the logs cannot show is the last part: Azure noticing that the replica
  is ready and passing on the request that woke it, usually 6 to 16 seconds.
  Test-TripPlanner.ps1 against a sleeping trip planner times the whole wake.

.EXAMPLE
  .\Get-TripPlannerWakes.ps1
  .\Get-TripPlannerWakes.ps1 -Hours 48 | Group-Object Revision
#>
[CmdletBinding()]
param(
    [int]$Hours = 24,
    [string]$ResourceGroup = 'rg-oba-mbta',
    [string]$AppName = 'ca-oba-mbta-otp-v2',
    [string]$Workspace = 'log-oba-mbta'
)

. (Join-Path $PSScriptRoot 'Common.ps1')

$workspaceId = (Invoke-Az resource show --resource-group $ResourceGroup --name $Workspace `
        --resource-type Microsoft.OperationalInsights/workspaces --query properties.customerId -o tsv | Out-String).Trim()

$query = @"
let app = '$AppName';
let platform = ContainerAppSystemLogs_CL
    | where TimeGenerated > ago(${Hours}h) and ContainerAppName_s == app and Reason_s == 'KEDAScaleTargetActivated'
    | project T = TimeGenerated, Kind = 'activated', Revision = RevisionName_s, Clock = '';
let planner = ContainerAppConsoleLogs_CL
    | where TimeGenerated > ago(${Hours}h) and ContainerAppName_s == app
    | where Log_s has 'OTP STARTING UP' or Log_s has 'Grizzly server running'
    | project T = TimeGenerated, Kind = iff(Log_s has 'OTP STARTING UP', 'starting', 'running'), Revision = RevisionName_s, Clock = substring(Log_s, 0, 12);
union platform, planner | order by T asc
"@

# The query goes in a file: it holds quotes and pipes that a command line would mangle.
$bodyFile = Join-Path ([System.IO.Path]::GetTempPath()) ("oba-wakes-{0}.json" -f [guid]::NewGuid().ToString('N'))
[System.IO.File]::WriteAllText($bodyFile, (@{ query = $query } | ConvertTo-Json -Compress))
try {
    $result = Invoke-AzJson rest --method post --url "https://api.loganalytics.io/v1/workspaces/$workspaceId/query" `
        --resource https://api.loganalytics.io --headers 'Content-Type=application/json' --body "@$bodyFile"
}
finally { Remove-Item $bodyFile -Force -ErrorAction SilentlyContinue }

$wake = $null
foreach ($row in @($result.tables[0].rows)) {
    $time = [DateTimeOffset]::Parse($row[0], [Globalization.CultureInfo]::InvariantCulture).UtcDateTime
    switch ($row[1]) {
        'activated' { $wake = @{ Activated = $time; Revision = ($row[2] -replace '^.*--', '') } }
        'starting' {
            if ($wake -and -not $wake.Starting) { $wake.Starting = $time; $wake.StartClock = [TimeSpan]::Parse($row[3]) }
        }
        'running' {
            if ($wake -and $wake.Starting) {
                $planner = ([TimeSpan]::Parse($row[3]) - $wake.StartClock).TotalSeconds
                if ($planner -lt 0) { $planner += 86400 }   # started before midnight, running after
                [pscustomobject]@{
                    Woken    = $wake.Activated.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
                    Revision = $wake.Revision
                    Platform = [math]::Round(($wake.Starting - $wake.Activated).TotalSeconds)
                    Planner  = [math]::Round($planner, 1)
                }
                $wake = $null
            }
        }
    }
}
