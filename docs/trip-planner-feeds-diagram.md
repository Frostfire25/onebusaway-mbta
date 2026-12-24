# Trip planner feeds

Where the trip planner's data comes from, and when each piece is read.

```mermaid
flowchart LR
  subgraph build["When the MBTA publishes a schedule: the daily job in Azure"]
    sched["MBTA schedule<br/>(GTFS file)"]
    streets["OpenStreetMap streets<br/>(Massachusetts, Rhode Island)"]
    gfile["Graph file<br/>inside the image"]
  end
  subgraph run["While the trip planner is awake, in Azure"]
    bikes["Bluebikes station feed<br/>(GBFS)"]
    planner["Trip planner<br/>OpenTripPlanner 2.10.0"]
  end
  phone["OneBusAway iPhone app"]

  sched --> gfile
  streets --> gfile
  gfile -->|"loaded at every start"| planner
  bikes -->|"read once a minute"| planner
  phone -->|"plan a trip"| planner
  phone -->|"bike stations for the map"| planner
```
