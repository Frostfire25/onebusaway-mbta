# Bike share in the trip planner

On 3 December 2026 the trip planner at `https://mbta-otp.merrimackcomputer.club`
started planning trips on Bluebikes, the Boston area's bike share. This page
says what was changed, which feeds the trip planner reads, and how they fit
together. A picture is in [trip-planner-feeds-diagram.md](trip-planner-feeds-diagram.md).

## What was changed

1. **One new file tells the trip planner about the bike feed:**
   `infra/otp/router-config.json`. It has one entry: read the Bluebikes
   feed once a minute. That is the whole of the bike share set-up.
2. **A new image was built with that file in it.** The schedule and the
   street map were not rebuilt; they were copied unchanged from the image
   that was already running, so transit and walking plans are the same as
   before. Checked on 42 trips: identical.
3. **Two memory settings were added** (`infra/otp.bicep`), so that reading
   the feed does not make the trip planner slower to start. The container is
   the same size and costs the same.
4. **The scripts learned two things.** `Build-TripPlannerImage.ps1` can reuse
   the schedule of an earlier image (`-GraphFromImage`), and
   `Test-TripPlanner.ps1` can ask for a bike share trip or the station list,
   the way the iPhone app does. `Get-TripPlannerWakes.ps1` is new and lists
   how long recent wake-ups took.

It was deployed as revision `ca-oba-mbta-otp-v2--d20261203194819`.

## The feeds

| Feed | What it gives the trip planner | When it is read |
| --- | --- | --- |
| **MBTA schedule** (GTFS), `https://cdn.mbta.com/MBTA_GTFS.zip` | Stops, routes and timetables | Every time the MBTA publishes a new one. Since 24 December 2026 a job in Azure checks once a day at 03:30 Boston time, and builds a new image when the feed has changed. |
| **OpenStreetMap streets** for Massachusetts and Rhode Island, from Geofabrik | Streets and paths, for walking and cycling | Not refreshed by itself: the copy downloaded on 29 November 2026 is used for every build. |
| **Bluebikes stations** (GBFS 2.3), `https://gbfs.bluebikes.com/gbfs/2.3/gbfs.json` | Where the stations are (596 on 3 December), and how many bikes and free docks each has right now | When the trip planner starts, then once a minute while it is awake. Not at all while it sleeps. |

The first two are combined into one "graph" file when the image is built,
and the trip planner loads that file every time it starts. The bike feed is
different: it is live, so the trip planner fetches it itself while running
and attaches each station to the nearest street.

The schedule has an end date, and after it the trip planner finds no transit.
That happened from 13 to 23 December 2026, because the image deployed on
3 December held a feed that ended on the 12th and nothing rebuilt it. The
daily job is what prevents it now, and it emails if the timetable gets within
14 days of its end. It is described in [infra/README.md](../infra/README.md)
under "Daily schedule refresh". The same job gives a name to the routes the
MBTA publishes without a short one, so a subway leg says "Red".

Not fed to the trip planner: live transit delays. It plans transit from the
timetable.

## What the trip planner can do now

- Plan a trip on a rented bike: walk to a station that has a bike, ride,
  leave the bike at a station that has a free dock, walk the rest. Example
  from the test: Park Street to Harvard Square in 40 minutes, bike from
  "Tremont St at Hamilton Pl" to "Harvard Square at Mass Ave/ Dunster".
- Offer that next to transit, so the app can show both.
- List the stations in an area with bikes and docks available, which is
  what the app's Bikes map layer shows.

## Trying it on the iPhone

The app shows bike share only in a region marked for it, and the public
"Boston" region is not. This link adds a separate test region with it on:

```
onebusaway://add-region?name=MBTA%20bike%20share%20test&oba-url=https%3A%2F%2Fmbta.merrimackcomputer.club&otp-graphql-url=https%3A%2F%2Fmbta-otp.merrimackcomputer.club%2Fotp&otp-graphql-bikeshare=true
```

The trip planner then offers the modes "Bikeshare Only" and "Transit +
Bikeshare", and the map gets a Bikes layer.

## Things to know

- **Cost.** In a region with bike share on, the app asks the trip planner
  for stations whenever the map is zoomed in, not only when a trip is
  planned. Every such request keeps the trip planner awake, at about 11
  cents an hour, for ten minutes. One test phone is cheap. Everyone in the
  public Boston region could keep it awake most of the day, which is up to
  about $78 a month.
- **Waking up.** The trip planner's own start takes 16 seconds, as before.
  The whole wake still depends on how quickly Azure starts the container.
  Four wakes were timed on 3 December: 44 and 52 seconds when Azure was
  quick, 64 and 66 seconds when it was slow, against the app's 60-second
  limit. The slow kind happened before bike share too, in about one wake in
  six. If the first plan fails, try again.
- **If the bike feed is down** when the trip planner starts, it still plans
  transit and walking, without bike share until its next start.
- **The feed's terms** are the
  [Bluebikes Data License Agreement](https://bluebikes.com/data-license-agreement).
  Using the data in a product or service is allowed and free. It may not be
  offered as a data set of its own, the service may not suggest it is
  endorsed by Bluebikes or the cities that own it, and their names and logos
  may not be used as branding without written permission.
- **Turning it off again.** Empty the `updaters` list in
  `infra/otp/router-config.json` and run
  `infra\scripts\Deploy-TripPlannerRefresh.ps1`. The daily job's next run
  builds an image without bike share and switches to it.

More detail, with the measurements, is in [infra/README.md](../infra/README.md)
under "Trip planner".
