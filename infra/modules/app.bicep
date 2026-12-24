// The API server (Maglev), its feed check, the availability test and
// the alerts. Deployed by main.bicep once the server image is in the registry.

param location string
param namePrefix string
@description('Added to the names of the app and the job; see environmentSuffix in main.bicep.')
param nameSuffix string
param tags object

param environmentId string
param registryLoginServer string
param appIdentityId string

@description('Server image in the registry, as repository:tag.')
param apiImage string
param revisionSuffix string

param containerCpu string
param containerMemory string
param memoryAlertBytes int
param apiMaxReplicas int
param scaleOutMemoryPercent int

@secure()
param apiKeys string
@secure()
param protectedApiKey string

@description('Custom domains to keep bound to the server, as the app reports them.')
param customDomains array

@description('The shares of traffic to keep, as the app reports them. Empty on a first deployment.')
param traffic array

param appInsightsName string
param logWorkspaceId string
param actionGroupId string

@description('Days before the end of the timetable in the server at which the schedule alert emails.')
param scheduleEndsAlertDays int
param enableAvailabilityTest bool

var image = '${registryLoginServer}/${apiImage}'

// What the outside availability test asks. The official OneBusAway phone apps
// use this key and the image accepts it.
var apiCheckPath = '/api/where/agencies-with-coverage.json?key=org.onebusaway.iphone'

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

var registries = [
  {
    server: registryLoginServer
    identity: appIdentityId
  }
]

var identity = {
  type: 'UserAssigned'
  userAssignedIdentities: {
    '${appIdentityId}': {}
  }
}

// ---------------------------------------------------------------------------
// API server
// ---------------------------------------------------------------------------

resource api 'Microsoft.App/containerApps@2024-03-01' = {
  name: 'ca-${namePrefix}-api${nameSuffix}'
  location: location
  tags: tags
  identity: identity
  properties: {
    managedEnvironmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      // Multiple, with each revision's share given by name: a new revision
      // starts beside the one that is serving and gets no requests. Deploy.ps1
      // then checks it on its own address and only after that gives it
      // everything (scripts/Switch-Revision.ps1). The previous revision is
      // stopped but kept, so going back is a matter of starting it again.
      activeRevisionsMode: 'Multiple'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        customDomains: empty(customDomains) ? null : customDomains
        traffic: empty(traffic) ? [
          {
            latestRevision: true
            weight: 100
          }
        ] : traffic
      }
      registries: registries
      secrets: [
        {
          name: 'maglev-api-keys'
          value: apiKeys
        }
        {
          name: 'maglev-protected-api-key'
          value: protectedApiKey
        }
      ]
    }
    template: {
      revisionSuffix: empty(revisionSuffix) ? null : revisionSuffix
      containers: [
        {
          name: 'maglev'
          image: image
          resources: {
            cpu: json(containerCpu)
            memory: containerMemory
          }
          // Everything else Maglev needs is in /app/config.json inside the
          // image (infra/maglev/config.json): the feeds and the port. The keys
          // given here replace the list in that file. The address of the
          // MBTA's schedule is there too: Maglev downloads it at every start
          // and once a day, and loads it when it has changed.
          env: [
            {
              name: 'TZ'
              value: 'America/New_York'
            }
            {
              name: 'GTFS_PROTECTED_API_KEYS'
              secretRef: 'maglev-protected-api-key'
            }
            {
              name: 'GTFS_API_KEYS'
              secretRef: 'maglev-api-keys'
            }
          ]
          // Maglev opens its port only once it can answer. A start is a few
          // seconds while the MBTA's feed is the one in the image, and a few
          // minutes once the MBTA has published since: the feed is loaded
          // before the port opens. The startup probe gives a start ten
          // minutes, and holds the liveness probe back until the port is open;
          // without it the liveness probe would restart a container that was
          // still loading, without end. /healthz needs no API key.
          probes: [
            {
              type: 'Startup'
              tcpSocket: {
                port: 8080
              }
              initialDelaySeconds: 10
              periodSeconds: 10
              timeoutSeconds: 3
              failureThreshold: 60
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/healthz'
                port: 8080
              }
              periodSeconds: 5
              timeoutSeconds: 3
              failureThreshold: 3
            }
            {
              // TCP only, and lenient: a slow response should not cost a restart.
              type: 'Liveness'
              tcpSocket: {
                port: 8080
              }
              periodSeconds: 30
              timeoutSeconds: 5
              failureThreshold: 10
            }
          ]
        }
      ]
      // One instance normally. A second is added while memory use is above
      // scaleOutMemoryPercent of the container's memory, and removed about
      // five minutes after it drops. Each instance holds its own copy of the
      // data: see apiMaxReplicas in main.bicep for what that means.
      scale: {
        minReplicas: 1
        maxReplicas: apiMaxReplicas
        rules: apiMaxReplicas > 1 ? [
          {
            name: 'memory-scaled-over'
            custom: {
              type: 'memory'
              metadata: {
                type: 'Utilization'
                value: string(scaleOutMemoryPercent)
              }
            }
          }
        ] : null
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Feed check, every six hours. Reports only; see scripts/feed-check.sh.
// ---------------------------------------------------------------------------

resource feedCheck 'Microsoft.App/jobs@2024-03-01' = {
  name: 'caj-${namePrefix}-feedcheck${nameSuffix}'
  location: location
  tags: tags
  identity: identity
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 600
      replicaRetryLimit: 1
      scheduleTriggerConfig: {
        // Four times a day, so that a server that has stopped updating itself
        // is reported within six hours of the alert's 36.
        cronExpression: '15 2,8,14,20 * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: registries
    }
    template: {
      containers: [
        {
          name: 'feed-check'
          // The server image, for its shell and wget. Maglev is not started.
          image: image
          command: [
            '/bin/sh'
            '-c'
            replace(loadTextContent('../scripts/feed-check.sh'), '\r', '')
          ]
          // The size of this short check, not of the server. The server's is
          // containerCpu and containerMemory, above.
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            {
              // The server's own address: the check asks whichever revision
              // is answering riders.
              name: 'SERVER_URL'
              value: apiUrl
            }
          ]
        }
      ]
    }
  }
}

// ---------------------------------------------------------------------------
// Availability test from outside Azure's network path to the app
// ---------------------------------------------------------------------------

var apiUrl = 'https://${api.properties.configuration.ingress.fqdn}'

resource availabilityTest 'Microsoft.Insights/webtests@2022-06-15' = {
  name: 'avail-${namePrefix}-api'
  location: location
  tags: union(tags, {
    'hidden-link:${appInsights.id}': 'Resource'
  })
  kind: 'standard'
  properties: {
    SyntheticMonitorId: 'avail-${namePrefix}-api'
    Name: 'OneBusAway API answers with the MBTA'
    // A disabled test runs nowhere and is not billed.
    Enabled: enableAvailabilityTest
    // Every 15 minutes from each of 5 locations: about one check every 3 minutes.
    Frequency: 900
    Timeout: 30
    Kind: 'standard'
    RetryEnabled: true
    Locations: [
      {
        Id: 'us-va-ash-azr'
      }
      {
        Id: 'us-il-ch1-azr'
      }
      {
        Id: 'us-tx-sn1-azr'
      }
      {
        Id: 'us-ca-sjc-azr'
      }
      {
        Id: 'us-fl-mia-edge'
      }
    ]
    Request: {
      RequestUrl: '${apiUrl}${apiCheckPath}'
      HttpVerb: 'GET'
      ParseDependentRequests: false
    }
    ValidationRules: {
      ExpectedHttpStatusCode: 200
      SSLCheck: true
      SSLCertRemainingLifetimeCheck: 7
      ContentValidation: {
        ContentMatch: '"name":"MBTA"'
        IgnoreCase: false
        PassIfTextFound: true
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Alerts
// ---------------------------------------------------------------------------

var alertActions = [
  {
    actionGroupId: actionGroupId
  }
]

resource availabilityAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${namePrefix}-not-answering'
  location: 'global'
  tags: tags
  properties: {
    description: 'The OneBusAway API did not answer correctly from at least 3 of 5 test locations.'
    severity: 1
    // Follows the test: with no results arriving there is nothing to judge.
    enabled: enableAvailabilityTest
    scopes: [
      availabilityTest.id
      appInsights.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.WebtestLocationAvailabilityCriteria'
      webTestId: availabilityTest.id
      componentId: appInsights.id
      failedLocationCount: 3
    }
    actions: alertActions
  }
}

resource restartAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${namePrefix}-restarted'
  location: 'global'
  tags: tags
  properties: {
    description: 'The OneBusAway API container restarted.'
    severity: 2
    enabled: true
    scopes: [
      api.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'restarts'
          metricNamespace: 'Microsoft.App/containerApps'
          metricName: 'RestartCount'
          operator: 'GreaterThan'
          threshold: 0
          timeAggregation: 'Total'
        }
      ]
    }
    actions: alertActions
  }
}

resource memoryAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'alert-${namePrefix}-memory-high'
  location: 'global'
  tags: tags
  properties: {
    description: 'The OneBusAway API container has been close to its memory limit for 15 minutes.'
    severity: 2
    enabled: true
    scopes: [
      api.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT15M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'memory'
          metricNamespace: 'Microsoft.App/containerApps'
          metricName: 'WorkingSetBytes'
          operator: 'GreaterThan'
          threshold: memoryAlertBytes
          timeAggregation: 'Average'
          // Each revision by itself. For the minute or two when a new
          // revision runs beside the old one, an average over both would not
          // be either one's figure.
          dimensions: [
            {
              name: 'RevisionName'
              operator: 'Include'
              values: [
                '*'
              ]
            }
          ]
        }
      ]
    }
    actions: alertActions
  }
}

// Tells the owner that a second instance is running and being billed. It can
// also fire for a few minutes when Azure replaces an instance and the old and
// new one overlap.
resource scaledOutAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = if (apiMaxReplicas > 1) {
  name: 'alert-${namePrefix}-scaled-out'
  location: 'global'
  tags: tags
  properties: {
    description: 'The OneBusAway API is running more than one instance. Each extra instance is billed at about 11 cents an hour while it exists.'
    severity: 3
    enabled: true
    autoMitigate: true
    scopes: [
      api.id
    ]
    evaluationFrequency: 'PT1M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'replicas'
          metricNamespace: 'Microsoft.App/containerApps'
          metricName: 'Replicas'
          operator: 'GreaterThan'
          threshold: 1
          timeAggregation: 'Maximum'
        }
      ]
    }
    actions: alertActions
  }
}

// Reads the newest line the feed check has printed. The server fetches the
// MBTA's feed by itself once a day, so a new feed is not a problem; the
// server failing to take one is. behind_hours is worked out by the check
// (scripts/feed-check.sh) and stays under about 24 while the server's own
// update works. The made-up row from the year 2000 makes silence detectable:
// without it, no log lines would mean no result and therefore no alert.
var feedStatusQuery = '''
union isfuzzy=true
    (ContainerAppConsoleLogs_CL | where Log_s has 'OBA_FEED_STATUS' | project TimeGenerated, Log_s),
    (print TimeGenerated = datetime(2000-01-01), Log_s = 'OBA_FEED_STATUS {}')
| summarize arg_max(TimeGenerated, Log_s)
| extend status = parse_json(extract('OBA_FEED_STATUS (.*)$', 1, Log_s))
| extend area = 'schedule', problem = case(
    TimeGenerated < ago(18h), 'The feed check has not reported in 18 hours.',
    tobool(status.server_reachable) == false, 'The feed check got no answer from the server.',
    tobool(status.feed_reachable) == false, 'The feed check could not download the MBTA feed.',
    isnull(toint(status.behind_hours)), 'The feed check could not tell whether the server holds the current MBTA feed.',
    toint(status.behind_hours) > 36, 'The server has not taken the current MBTA feed in over 36 hours: its own daily update is failing. Run infra/scripts/Deploy.ps1 to put the current feed in by hand, then look in the server log for: Error updating GTFS data.',
    toint(status.days_left) < __DAYS__ and tobool(status.current), 'The timetable in the server ends in fewer than __DAYS__ days, and it is the current MBTA feed. Nothing to do unless the MBTA has still not published a new one a few days before the end.',
    toint(status.days_left) < __DAYS__, 'The timetable in the server ends in fewer than __DAYS__ days and the MBTA has published a newer feed.',
    '')
| where isnotempty(problem)
| summarize arg_max(TimeGenerated, problem, Log_s) by area
'''

resource feedStatusAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${namePrefix}-schedule'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    displayName: 'OneBusAway schedule needs attention'
    description: 'The server has stopped taking new MBTA feeds, its timetable is about to run out, or the feed check has gone quiet or cannot reach the server or the feed.'
    severity: 2
    enabled: true
    scopes: [
      logWorkspaceId
    ]
    evaluationFrequency: 'PT1H'
    windowSize: 'P2D'
    criteria: {
      allOf: [
        {
          query: replace(feedStatusQuery, '__DAYS__', string(scheduleEndsAlertDays))
          timeAggregation: 'Count'
          dimensions: [
            {
              name: 'area'
              operator: 'Include'
              values: [
                '*'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    // One email when the problem appears, not one per hour.
    autoMitigate: true
    // The log table does not exist until the first container has logged.
    skipQueryValidation: true
    actions: {
      actionGroups: [
        actionGroupId
      ]
    }
  }
  dependsOn: [
    feedCheck
  ]
}

output containerAppName string = api.name
output feedCheckJobName string = feedCheck.name
output apiUrl string = apiUrl
