// The API server, its two scheduled checks, the availability test and the
// alerts. Deployed by main.bicep once the server image is in the registry.

param location string
param namePrefix string
@description('Added to the names of the app and the jobs; see environmentSuffix in main.bicep.')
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
param javaMaxHeap string
param mallocArenaMax int
param memoryAlertBytes int
param apiMaxReplicas int
param scaleOutRequestsPerSecond int
param telemetrySamplingPercentage int

@description('ManagedIdentity or Password; see main.bicep.')
param dbSignIn string
param jdbcUrl string
@description('Empty with ManagedIdentity: the driver refuses a token together with a user name.')
param dbUser string
@secure()
param dbPassword string

@description('Custom domains to keep bound to the server, as the app reports them.')
param customDomains array

param appInsightsName string
param logWorkspaceId string
param actionGroupId string
param databaseId string

param feedLastModified string
param feedEndDate string
param enableRealtimeFetchAlert bool
param enableAvailabilityTest bool

var image = '${registryLoginServer}/${apiImage}'

// The official OneBusAway phone apps use this key and the image accepts it.
var healthPath = '/api/where/agencies-with-coverage.json?key=org.onebusaway.iphone'

// Same feeds as the local Compose file: agency 1 is the MBTA, 3 is Cape Cod RTA.
var realtimeFeeds = '[{"tripUpdatesUrl":"https://cdn.mbta.com/realtime/TripUpdates.pb","vehiclePositionsUrl":"https://cdn.mbta.com/realtime/VehiclePositions.pb","alertsUrl":"https://cdn.mbta.com/realtime/Alerts.pb","refreshInterval":"30","agencyIds":["1","3"]}]'

// Keeps Application Insights data small. Measured on the first deployment:
// recording every database query and every warning produced 1.5 to 2 GB a day,
// several times the workspace's daily cap. Individual database queries are
// not recorded, and server log lines are collected at error level only.
// Requests (with the work done inside them) and error lines are recorded at
// telemetrySamplingPercentage; each recorded item carries an item count, so
// totals in queries remain right. The server's own downloads from
// cdn.mbta.com stay at 100% because the optional realtime-fetch alert counts
// them. Metrics and the availability test are never sampled.
// Two attribute names are listed for each rule because the name differs
// between agent versions; an entry that matches nothing is harmless. The
// database rule matches any database, whatever the driver calls itself.
var agentConfig = {
  sampling: {
    percentage: telemetrySamplingPercentage
    overrides: [
      {
        telemetryType: 'dependency'
        attributes: [
          {
            key: 'url.full'
            value: 'https?://cdn\\.mbta\\.com/.*'
            matchType: 'regexp'
          }
        ]
        percentage: 100
      }
      {
        telemetryType: 'dependency'
        attributes: [
          {
            key: 'http.url'
            value: 'https?://cdn\\.mbta\\.com/.*'
            matchType: 'regexp'
          }
        ]
        percentage: 100
      }
      {
        telemetryType: 'dependency'
        attributes: [
          {
            key: 'db.system'
            value: '.+'
            matchType: 'regexp'
          }
        ]
        percentage: 0
      }
      {
        telemetryType: 'dependency'
        attributes: [
          {
            key: 'db.system.name'
            value: '.+'
            matchType: 'regexp'
          }
        ]
        percentage: 0
      }
    ]
  }
  instrumentation: {
    logging: {
      level: 'ERROR'
    }
  }
}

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

// Read here rather than passed in, so that what-if can still show this
// module's contents before the identity exists.
resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: last(split(appIdentityId, '/'))
}

var useIdentity = dbSignIn == 'ManagedIdentity'

// How the server proves who it is to the database. With the identity there is
// nothing secret to hold: the class named in jdbcUrl fetches a token for the
// identity whose client ID is given here. With a password, the password comes
// from a container app secret. The hourly database check signs in the same way.
var dbSecrets = useIdentity ? [] : [
  {
    name: 'jdbc-password'
    value: dbPassword
  }
]
var dbCredentialEnv = useIdentity ? [
  {
    name: 'AZURE_CLIENT_ID'
    value: appIdentity.properties.clientId
  }
] : [
  {
    name: 'JDBC_PASSWORD'
    secretRef: 'jdbc-password'
  }
]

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
      // A new revision takes traffic only after it passes its probes; the old
      // one keeps serving until then. scripts/Set-MaglevSplit.ps1 changes this
      // to Multiple while Maglev runs beside the server, and back; Deploy.ps1
      // refuses to run in between.
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        customDomains: empty(customDomains) ? null : customDomains
      }
      registries: registries
      secrets: concat(dbSecrets, [
        {
          name: 'appinsights-connection-string'
          value: appInsights.properties.ConnectionString
        }
      ])
    }
    template: {
      revisionSuffix: empty(revisionSuffix) ? null : revisionSuffix
      containers: [
        {
          name: 'oba-api'
          image: image
          resources: {
            cpu: json(containerCpu)
            memory: containerMemory
          }
          env: concat([
            {
              name: 'TZ'
              value: 'America/New_York'
            }
            {
              name: 'CATALINA_OPTS'
              value: '-Xmx${javaMaxHeap}'
            }
            {
              name: 'JDBC_URL'
              value: jdbcUrl
            }
            {
              name: 'JDBC_DRIVER'
              value: 'com.microsoft.sqlserver.jdbc.SQLServerDriver'
            }
            {
              name: 'JDBC_USER'
              value: dbUser
            }
            {
              name: 'GTFS_RT_FEEDS'
              value: realtimeFeeds
            }
            // TEST_API_KEY is deliberately not set.
            {
              name: 'JAVA_TOOL_OPTIONS'
              value: '-javaagent:/opt/appinsights/applicationinsights-agent.jar'
            }
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              secretRef: 'appinsights-connection-string'
            }
            {
              name: 'APPLICATIONINSIGHTS_ROLE_NAME'
              value: 'oba-api'
            }
            {
              name: 'APPLICATIONINSIGHTS_CONFIGURATION_CONTENT'
              value: string(agentConfig)
            }
            {
              name: 'FEED_LAST_MODIFIED'
              value: feedLastModified
            }
            {
              name: 'FEED_END_DATE'
              value: feedEndDate
            }
          ], dbCredentialEnv, [
            {
              // Limits how many separate pools the C library keeps for native
              // memory. Without it, memory outside the Java heap grows each
              // time many requests arrive at once and is not given back.
              name: 'MALLOC_ARENA_MAX'
              value: string(mallocArenaMax)
            }
          ])
          probes: [
            {
              // The server took 141 s to answer on 1 CPU locally. This allows
              // about 11 minutes while staying inside the documented limit of
              // 10 failures per probe.
              type: 'Startup'
              httpGet: {
                path: healthPath
                port: 8080
              }
              initialDelaySeconds: 60
              periodSeconds: 60
              timeoutSeconds: 10
              failureThreshold: 10
            }
            {
              type: 'Readiness'
              httpGet: {
                path: healthPath
                port: 8080
              }
              periodSeconds: 30
              timeoutSeconds: 10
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
      // One instance normally. A second is added while the server receives
      // more than scaleOutRequestsPerSecond (Azure counts the requests of the
      // past 15 seconds and divides by 15) and removed about five minutes
      // after traffic drops. Each instance polls the feeds itself, so two
      // instances can give slightly different predictions for up to 30 s.
      scale: {
        minReplicas: 1
        maxReplicas: apiMaxReplicas
        rules: apiMaxReplicas > 1 ? [
          {
            name: 'requests-per-second'
            http: {
              metadata: {
                concurrentRequests: string(scaleOutRequestsPerSecond)
              }
            }
          }
        ] : null
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Daily feed check. Reports only; see scripts/feed-check.sh.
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
      replicaTimeout: 300
      replicaRetryLimit: 1
      scheduleTriggerConfig: {
        // 08:15 UTC, early morning in Boston.
        cronExpression: '15 8 * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: registries
    }
    template: {
      containers: [
        {
          name: 'feed-check'
          image: image
          command: [
            '/bin/bash'
            '-c'
            replace(loadTextContent('../scripts/feed-check.sh'), '\r', '')
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            {
              name: 'FEED_LAST_MODIFIED'
              value: feedLastModified
            }
            {
              name: 'FEED_END_DATE'
              value: feedEndDate
            }
          ]
        }
      ]
    }
  }
}

// ---------------------------------------------------------------------------
// Hourly database sign-in check. Reports only; see scripts/db-check.sh.
//
// Signs in exactly as the server does (same image, identity, URL and
// credentials) and reads one of the server's tables. Each run is a new
// process with no token of its own yet, so it also shows every hour that the
// identity can still get a token the database accepts.
// ---------------------------------------------------------------------------

resource dbCheck 'Microsoft.App/jobs@2024-03-01' = {
  name: 'caj-${namePrefix}-dbcheck${nameSuffix}'
  location: location
  tags: tags
  identity: identity
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: 'Schedule'
      replicaTimeout: 180
      replicaRetryLimit: 0
      scheduleTriggerConfig: {
        cronExpression: '5 * * * *'
        parallelism: 1
        replicaCompletionCount: 1
      }
      registries: registries
      secrets: dbSecrets
    }
    template: {
      containers: [
        {
          name: 'db-check'
          image: image
          command: [
            '/bin/bash'
            '-c'
            replace(loadTextContent('../scripts/db-check.sh'), '\r', '')
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: concat([
            {
              name: 'JDBC_URL'
              value: jdbcUrl
            }
            {
              name: 'JDBC_USER'
              value: dbUser
            }
          ], dbCredentialEnv)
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
      RequestUrl: '${apiUrl}${healthPath}'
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
          // Each revision by itself. When Maglev runs beside the Java server
          // (Set-MaglevSplit.ps1), an average over both revisions sits near
          // half the Java server's figure and could never reach the threshold.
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

// Tells the owner that a second instance is running and being billed. The
// replica count is read per revision and the largest is taken, so the minute
// or two when an old and a new revision overlap during a deployment (one
// instance each) does not fire it.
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

resource databaseHealthAlert 'Microsoft.Insights/activityLogAlerts@2020-10-01' = {
  name: 'alert-${namePrefix}-database-health'
  location: 'global'
  tags: tags
  properties: {
    description: 'Azure reported a health change for the OneBusAway database.'
    enabled: true
    scopes: [
      databaseId
    ]
    condition: {
      allOf: [
        {
          field: 'category'
          equals: 'ResourceHealth'
        }
      ]
    }
    actions: {
      actionGroups: alertActions
    }
  }
}

// Reads the lines the two scheduled jobs print, and the server's own complaint
// when it cannot get a database token. The made-up rows from the year 2000
// make silence detectable: without them, no log lines would mean no result
// and therefore no alert. Each row that comes out is one problem; the rule
// below treats the schedule and the database as separate alerts, so that an
// open schedule alert does not hide a database one.
var feedStatusQuery = '''
let feed = union isfuzzy=true
    (ContainerAppConsoleLogs_CL | where Log_s has 'OBA_FEED_STATUS' | project TimeGenerated, Log_s),
    (print TimeGenerated = datetime(2000-01-01), Log_s = 'OBA_FEED_STATUS {}')
  | summarize arg_max(TimeGenerated, Log_s)
  | extend status = parse_json(extract('OBA_FEED_STATUS (.*)$', 1, Log_s))
  | extend area = 'schedule', problem = case(
      TimeGenerated < ago(36h), 'The daily feed check has not reported in 36 hours.',
      tobool(status.update_available), 'The MBTA has published a new schedule feed. Run infra/scripts/Update-Bundle.ps1.',
      toint(status.days_left) < 4, 'The schedule in the running server ends in fewer than 4 days.',
      tobool(status.feed_reachable) == false, 'The daily feed check could not reach the MBTA feed.',
      '');
let database = union isfuzzy=true
    (ContainerAppConsoleLogs_CL | where Log_s has 'OBA_DB_STATUS' | project TimeGenerated, Log_s),
    (print TimeGenerated = datetime(2000-01-01), Log_s = 'OBA_DB_STATUS none')
  | summarize arg_max(TimeGenerated, Log_s)
  | extend area = 'database', problem = case(
      TimeGenerated < ago(3h), 'The hourly database check has not reported in 3 hours.',
      Log_s !has 'OBA_DB_STATUS ok', 'The hourly check could not sign in to the database the way the server does.',
      '');
let token = union isfuzzy=true
    (ContainerAppConsoleLogs_CL | where TimeGenerated > ago(2h) and Log_s has 'oba-dbauth: ERROR' | project TimeGenerated, Log_s),
    (print TimeGenerated = datetime(2000-01-01), Log_s = '')
  | summarize arg_max(TimeGenerated, Log_s)
  | extend area = 'database', problem = iff(isnotempty(Log_s), 'The server could not get a token to sign in to its database.', '');
union feed, database, token
| where isnotempty(problem)
| summarize arg_max(TimeGenerated, problem, Log_s) by area
'''

resource feedStatusAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${namePrefix}-schedule'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    displayName: 'OneBusAway schedule or database needs attention'
    description: 'A new MBTA feed is available, the schedule is about to run out, the server cannot sign in to its database, or one of the scheduled checks has gone quiet.'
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
          query: feedStatusQuery
          timeAggregation: 'Count'
          // One alert for the schedule and one for the database, each with
          // its own email when it appears and when it clears.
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
    dbCheck
  ]
}

// Off by default: it relies on the Application Insights agent recording the
// server's downloads from cdn.mbta.com, which has not been confirmed.
resource realtimeFetchAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = if (enableRealtimeFetchAlert) {
  name: 'alert-${namePrefix}-realtime-fetch'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    displayName: 'OneBusAway is not fetching MBTA realtime feeds'
    description: 'No successful download from cdn.mbta.com was recorded in the last 15 minutes.'
    severity: 2
    enabled: true
    scopes: [
      logWorkspaceId
    ]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT15M'
    criteria: {
      allOf: [
        {
          query: 'AppDependencies | where Target has "cdn.mbta.com" and Success == true | summarize fetches = count() | where fetches == 0'
          timeAggregation: 'Count'
          operator: 'GreaterThan'
          threshold: 0
          failingPeriods: {
            numberOfEvaluationPeriods: 1
            minFailingPeriodsToAlert: 1
          }
        }
      ]
    }
    autoMitigate: true
    skipQueryValidation: true
    actions: {
      actionGroups: [
        actionGroupId
      ]
    }
  }
  dependsOn: [
    api
  ]
}

output containerAppName string = api.name
output feedCheckJobName string = feedCheck.name
output dbCheckJobName string = dbCheck.name
output apiUrl string = apiUrl
