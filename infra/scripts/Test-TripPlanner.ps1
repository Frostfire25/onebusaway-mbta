<#
.SYNOPSIS
  Plans one trip on the trip planner, the way the OneBusAway iPhone app does.

.DESCRIPTION
  Sends the same GraphQL query, with the same date and time formats, as
  OTPKit 0.17.0 (the library inside app version 26.4.0). If the trip planner
  is asleep, the first request wakes it; the time that takes is printed.

.EXAMPLE
  .\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BaseUrl,
    [double[]] $From = @(42.35640, -71.06240),   # Park Street
    [double[]] $To = @(42.37340, -71.11890),     # Harvard Square
    [datetime] $When = (Get-Date),
    [int] $TimeoutSeconds = 240
)

$ErrorActionPreference = 'Stop'

$query = @'
query TripPlan(
  $from: InputCoordinates!
  $to: InputCoordinates!
  $date: String!
  $time: String!
  $transportModes: [TransportMode!]
  $arriveBy: Boolean
  $wheelchair: Boolean
  $maxWalkDistance: Float
) {
  plan(
    from: $from
    to: $to
    date: $date
    time: $time
    transportModes: $transportModes
    arriveBy: $arriveBy
    wheelchair: $wheelchair
    maxWalkDistance: $maxWalkDistance
  ) {
    date
    from { name lon lat vertexType }
    to { name lon lat vertexType }
    routingErrors { code description }
    itineraries {
      duration
      startTime
      endTime
      walkTime
      waitingTime
      walkDistance
      elevationLost
      elevationGained
      numberOfTransfers
      legs {
        startTime
        endTime
        mode
        route {
          shortName
          type
          color
          textColor
          agency { name }
        }
        from {
          name lon lat vertexType stop { gtfsId code }
          vehicleRentalStation { stationId }
          rentalVehicle { vehicleId }
        }
        to {
          name lon lat vertexType stop { gtfsId code }
          vehicleRentalStation { stationId }
          rentalVehicle { vehicleId }
        }
        legGeometry { points length }
        distance
        transitLeg
        rentedBike
        duration
        realTime
        departureDelay
        arrivalDelay
        headsign
        intermediatePlaces { name lon lat vertexType stop { gtfsId code } }
        steps { distance streetName relativeDirection lon lat }
      }
    }
  }
}
'@

$en = [Globalization.CultureInfo]::InvariantCulture
$body = @{
    query     = $query
    variables = @{
        from            = @{ lat = $From[0]; lon = $From[1] }
        to              = @{ lat = $To[0]; lon = $To[1] }
        date            = $When.ToString('MM-dd-yyyy', $en)
        time            = $When.ToString('h:mm tt', $en)
        transportModes  = @(@{ mode = 'TRANSIT' }, @{ mode = 'WALK' })
        arriveBy        = $false
        wheelchair      = $false
        maxWalkDistance = 800.0
    }
} | ConvertTo-Json -Depth 6 -Compress

$url = $BaseUrl.TrimEnd('/')
if ($url -notmatch '/otp$') { $url += '/otp' }
$url += '/gtfs/v1'

$timer = [Diagnostics.Stopwatch]::StartNew()
$response = Invoke-RestMethod -Method Post -Uri $url -ContentType 'application/json' -Body $body -TimeoutSec $TimeoutSeconds
$seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)

if ($response.errors) {
    throw "The trip planner rejected the query: $($response.errors[0].message)"
}

$plan = $response.data.plan
"Answered in $seconds s: $($plan.itineraries.Count) itineraries for $($When.ToString('MM-dd-yyyy h:mm tt', $en))"
foreach ($e in $plan.routingErrors) { "  routing error: $($e.code) $($e.description)" }

$epoch = [datetime]'1970-01-01Z'
foreach ($it in $plan.itineraries) {
    $start = $epoch.AddMilliseconds($it.startTime).ToLocalTime().ToString('HH:mm')
    $end = $epoch.AddMilliseconds($it.endTime).ToLocalTime().ToString('HH:mm')
    $legs = ($it.legs | ForEach-Object {
        if ($_.transitLeg) { "$($_.mode) $($_.route.shortName) $($_.from.name) -> $($_.to.name)" }
        else { "$($_.mode) $([int]$_.distance) m" }
    }) -join ' | '
    "  $start-$end ($([int]($it.duration / 60)) min): $legs"
}

if ($plan.itineraries.Count -eq 0) { exit 1 }
