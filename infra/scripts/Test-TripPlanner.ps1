<#
.SYNOPSIS
  Plans one trip on the trip planner, the way the OneBusAway iPhone app does.

.DESCRIPTION
  Sends the same GraphQL queries, with the same date and time formats, as
  OTPKit 0.17.0 (the library inside app version 26.4.0). If the trip planner
  is asleep, the first request wakes it; the time that takes is printed.

  -Mode chooses what the app's mode picker would send:
    Transit            transit and walking (the default)
    Walk               walking only
    BikeRental         "Bikeshare Only": a rented bike and walking
    TransitBikeRental  "Transit + Bikeshare"
  -Rentals asks instead for the bike share stations around -From, as the
  app's Bikes map layer does.

.EXAMPLE
  .\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club
  .\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club -Mode BikeRental
  .\Test-TripPlanner.ps1 -BaseUrl https://mbta-otp.merrimackcomputer.club -Rentals
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $BaseUrl,
    [double[]] $From = @(42.35640, -71.06240),   # Park Street
    [double[]] $To = @(42.37340, -71.11890),     # Harvard Square
    [datetime] $When = (Get-Date),
    [ValidateSet('Transit', 'Walk', 'BikeRental', 'TransitBikeRental')]
    [string] $Mode = 'Transit',
    [switch] $Rentals,
    [int] $TimeoutSeconds = 240
)

$ErrorActionPreference = 'Stop'

$url = $BaseUrl.TrimEnd('/')
if ($url -notmatch '/otp$') { $url += '/otp' }
$url += '/gtfs/v1'

if ($Rentals) {
    $rentalsQuery = @'
query VehicleRentalsByBbox(
  $minLat: CoordinateValue!
  $maxLat: CoordinateValue!
  $minLon: CoordinateValue!
  $maxLon: CoordinateValue!
) {
  vehicleRentalsByBbox(
    minimumLatitude: $minLat
    maximumLatitude: $maxLat
    minimumLongitude: $minLon
    maximumLongitude: $maxLon
  ) {
    __typename
    ... on VehicleRentalStation {
      stationId
      name
      lat
      lon
      vehiclesAvailable
      spacesAvailable
      allowPickupNow
      allowDropoffNow
      operative
      rentalNetwork { networkId url }
      rentalUris { ios android web }
      availableVehicles {
        total
        byType { count vehicleType { formFactor } }
      }
      availableSpaces { total }
    }
    ... on RentalVehicle {
      vehicleId
      name
      lat
      lon
      allowPickupNow
      operative
      rentalNetwork { networkId url }
      rentalUris { ios android web }
      vehicleType { formFactor propulsionType }
      fuel { percent range }
    }
  }
}
'@
    # About one kilometre each way from -From.
    $rentalsBody = @{
        query     = $rentalsQuery
        variables = @{
            minLat = $From[0] - 0.009; maxLat = $From[0] + 0.009
            minLon = $From[1] - 0.012; maxLon = $From[1] + 0.012
        }
    } | ConvertTo-Json -Depth 4 -Compress

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $response = Invoke-RestMethod -Method Post -Uri $url -ContentType 'application/json' -Body $rentalsBody -TimeoutSec $TimeoutSeconds
    $seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)
    if ($response.errors) { throw "The trip planner rejected the query: $($response.errors[0].message)" }

    $places = @($response.data.vehicleRentalsByBbox)
    $stations = @($places | Where-Object { $_.__typename -eq 'VehicleRentalStation' })
    "Answered in $seconds s: $($stations.Count) stations and $($places.Count - $stations.Count) loose vehicles within about 1 km"
    foreach ($s in $stations | Sort-Object name | Select-Object -First 8) {
        "  $($s.name): $($s.vehiclesAvailable) bikes, $($s.spacesAvailable) docks ($($s.rentalNetwork.networkId))"
    }
    if ($places.Count -eq 0) { exit 1 }
    return
}

# The modes OTPKit puts on the wire for each choice in its mode picker.
$rentedBike = @{ mode = 'BICYCLE'; qualifier = 'RENT' }
$transportModes = switch ($Mode) {
    'Walk' { , @(@{ mode = 'WALK' }) }
    'BikeRental' { , @($rentedBike, @{ mode = 'WALK' }) }
    'TransitBikeRental' { , @(@{ mode = 'TRANSIT' }, @{ mode = 'WALK' }, $rentedBike) }
    default { , @(@{ mode = 'TRANSIT' }, @{ mode = 'WALK' }) }
}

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
        transportModes  = $transportModes
        arriveBy        = $false
        wheelchair      = $false
        maxWalkDistance = 800.0
    }
} | ConvertTo-Json -Depth 6 -Compress

$timer = [Diagnostics.Stopwatch]::StartNew()
$response = Invoke-RestMethod -Method Post -Uri $url -ContentType 'application/json' -Body $body -TimeoutSec $TimeoutSeconds
$seconds = [math]::Round($timer.Elapsed.TotalSeconds, 1)

if ($response.errors) {
    throw "The trip planner rejected the query: $($response.errors[0].message)"
}

$plan = $response.data.plan
$withRentedBike = @($plan.itineraries | Where-Object { $_.legs | Where-Object { $_.rentedBike } }).Count
"Answered in $seconds s: $($plan.itineraries.Count) itineraries ($withRentedBike with a rented bike) for $($When.ToString('MM-dd-yyyy h:mm tt', $en)), mode $Mode"
foreach ($e in $plan.routingErrors) { "  routing error: $($e.code) $($e.description)" }

$epoch = [datetime]'1970-01-01Z'
foreach ($it in $plan.itineraries) {
    $start = $epoch.AddMilliseconds($it.startTime).ToLocalTime().ToString('HH:mm')
    $end = $epoch.AddMilliseconds($it.endTime).ToLocalTime().ToString('HH:mm')
    $legs = ($it.legs | ForEach-Object {
        if ($_.transitLeg) { "$($_.mode) $($_.route.shortName) $($_.from.name) -> $($_.to.name)" }
        elseif ($_.rentedBike) { "RENTED $($_.mode) $([int]$_.distance) m $($_.from.name) -> $($_.to.name)" }
        else { "$($_.mode) $([int]$_.distance) m" }
    }) -join ' | '
    "  $start-$end ($([int]($it.duration / 60)) min): $legs"
}

if ($plan.itineraries.Count -eq 0) { exit 1 }
