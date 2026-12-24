// The trip planner's daily schedule refresh: a scheduled job that puts the
// trip planner on the MBTA's newest feed, the identity it runs as, and the
// alert that emails when it fails or the timetable is running out. What the
// job does is in otp-refresh/refresh.py.
//
// Deployed on its own by scripts/Deploy-TripPlannerRefresh.ps1. The
// environment, the registry, the trip planner and the action group are only
// referenced here, never changed.

targetScope = 'resourceGroup'

param location string = resourceGroup().location
param namePrefix string = 'oba-mbta'

@description('Added to the names of the environment, the trip planner and this job; see environmentSuffix in main.bicep.')
param environmentSuffix string = '-v2'

@description('The job\'s own image in the registry, as repository:tag.')
param refreshImage string

@description('The trip planner image without a graph, as repository:tag. The job adds each new graph to it.')
param baseImage string

@description('The trip planner\'s recipe (scripts/TripPlannerRecipe.ps1), the last part of every image tag the job makes.')
param recipe string

@description('When the job runs, as a cron expression in UTC. Empty: the job only runs when started by hand. 08:30 UTC is 03:30 in Boston in winter and 04:30 in summer, after the last train.')
param schedule string = '30 8 * * *'

@description('Building the graph needs about 6 GiB; this is the largest size a Consumption job can have.')
param jobCpu string = '4.0'
param jobMemory string = '8Gi'

@description('Java heap for the graph build.')
param buildHeap string = '6g'

@description('Email when the running timetable ends in fewer days than this.')
param warnDaysLeft int = 14

@description('Off while the job has no schedule: with no daily run the alert would report silence.')
param enableAlert bool = !empty(schedule)

@description('Name of the registry token that may delete images in the trip planner\'s repository and nowhere else. With an empty password the job removes nothing.')
param pruneUser string = ''
@secure()
param prunePassword string = ''

param feedUrl string = 'https://cdn.mbta.com/MBTA_GTFS.zip'

var tags = {
  project: 'onebusaway-mbta'
  purpose: 'phone-test'
  component: 'trip-planner-refresh'
}

resource environment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: 'cae-${namePrefix}${environmentSuffix}'
}

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: 'croba${uniqueString(resourceGroup().id)}'
}

resource tripPlanner 'Microsoft.App/containerApps@2025-01-01' existing = {
  name: 'ca-${namePrefix}-otp${environmentSuffix}'
}

resource logWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = {
  name: 'log-${namePrefix}'
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' existing = {
  name: 'ag-${namePrefix}'
}

// The job's own identity, so that what it may do is separate from what the
// apps may do.
resource refreshIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${namePrefix}-otp-refresh'
  location: location
  tags: tags
}

// Pull its own image and the base image, push the trip planner image it makes.
var acrPushRoleId = '8311e382-0749-4cb8-b61a-304f252e45ec'
resource pushImages 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, refreshIdentity.id, acrPushRoleId)
  scope: registry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPushRoleId)
    principalId: refreshIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// Read the trip planner and change its image. On this one app only.
var containerAppsContributorRoleId = '358470bc-b998-42bd-ab17-a7e34c199c0f'
resource changeTripPlanner 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(tripPlanner.id, refreshIdentity.id, containerAppsContributorRoleId)
  scope: tripPlanner
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', containerAppsContributorRoleId)
    principalId: refreshIdentity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

var canPrune = !empty(prunePassword)

resource refreshJob 'Microsoft.App/jobs@2025-01-01' = {
  name: 'caj-${namePrefix}-otprefresh${environmentSuffix}'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${refreshIdentity.id}': {}
    }
  }
  properties: {
    environmentId: environment.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: empty(schedule) ? 'Manual' : 'Schedule'
      scheduleTriggerConfig: empty(schedule) ? null : {
        cronExpression: schedule
        parallelism: 1
        replicaCompletionCount: 1
      }
      manualTriggerConfig: empty(schedule) ? {
        parallelism: 1
        replicaCompletionCount: 1
      } : null
      // A graph build takes about ten minutes; a run that hangs is stopped.
      replicaTimeout: 2700
      // A failed run is not repeated: the next day's run tries again.
      replicaRetryLimit: 0
      registries: [
        {
          server: registry.properties.loginServer
          identity: refreshIdentity.id
        }
      ]
      secrets: canPrune ? [
        {
          name: 'prune-password'
          value: prunePassword
        }
      ] : []
    }
    template: {
      containers: [
        {
          name: 'refresh'
          image: '${registry.properties.loginServer}/${refreshImage}'
          resources: {
            cpu: json(jobCpu)
            memory: jobMemory
          }
          env: concat([
            {
              name: 'AZURE_CLIENT_ID'
              value: refreshIdentity.properties.clientId
            }
            {
              name: 'APP_RESOURCE_ID'
              value: tripPlanner.id
            }
            {
              name: 'REGISTRY'
              value: registry.properties.loginServer
            }
            {
              name: 'IMAGE_REPOSITORY'
              value: 'oba-mbta-otp'
            }
            {
              name: 'BASE_IMAGE'
              value: '${registry.properties.loginServer}/${baseImage}'
            }
            {
              name: 'RECIPE'
              value: recipe
            }
            {
              name: 'FEED_URL'
              value: feedUrl
            }
            {
              name: 'BUILD_HEAP'
              value: buildHeap
            }
          ], canPrune ? [
            {
              name: 'PRUNE_USER'
              value: pruneUser
            }
            {
              name: 'PRUNE_PASSWORD'
              secretRef: 'prune-password'
            }
          ] : [])
        }
      ]
    }
  }
  dependsOn: [
    pushImages
    changeTripPlanner
  ]
}

// Reads the line every run ends with. The made-up row from the year 2000
// makes silence detectable: without it, no log lines would mean no result and
// therefore no alert. The marker differs from the server's OBA_FEED_STATUS,
// so neither alert reads the other's line. "problem" is short because it is
// what the email shows; the full reason is in the status line itself.
var refreshStatusQuery = replace('''
union isfuzzy=true
    (ContainerAppConsoleLogs_CL | where Log_s has 'OTP_REFRESH_STATUS' | project TimeGenerated, Log_s),
    (print TimeGenerated = datetime(2000-01-01), Log_s = 'OTP_REFRESH_STATUS {}')
| summarize arg_max(TimeGenerated, Log_s)
| extend status = parse_json(extract('OTP_REFRESH_STATUS (.*)$', 1, Log_s))
| extend area = 'trip planner schedule', problem = case(
    TimeGenerated < ago(36h), 'The daily refresh has not reported in 36 hours.',
    tostring(status.put_back) == 'true', 'Refresh failed after the switch. The trip planner was put back on its OLD timetable.',
    tostring(status.put_back) == 'failed', 'Refresh failed after the switch and the old image could not be put back. The trip planner needs attention now.',
    tobool(status.ok) == false, 'Refresh failed. The trip planner was not changed and is on its old timetable.',
    toint(status.days_left) < WARN_DAYS, 'The timetable ends within WARN_DAYS days and the MBTA has published nothing that runs longer.',
    '')
| where isnotempty(problem)
| summarize arg_max(TimeGenerated, Log_s) by area, problem
''', 'WARN_DAYS', string(warnDaysLeft))

resource refreshAlert 'Microsoft.Insights/scheduledQueryRules@2023-03-15-preview' = {
  name: 'alert-${namePrefix}-otp-schedule'
  location: location
  tags: tags
  kind: 'LogAlert'
  properties: {
    displayName: 'Trip planner schedule needs attention'
    description: 'The daily refresh of the trip planner failed or has gone quiet, or its timetable is about to run out. The email names the problem; the reason in full is the "reason" in the last OTP_REFRESH_STATUS line of the job caj-${namePrefix}-otprefresh${environmentSuffix}.'
    severity: 2
    enabled: enableAlert
    scopes: [
      logWorkspace.id
    ]
    evaluationFrequency: 'PT1H'
    windowSize: 'P2D'
    criteria: {
      allOf: [
        {
          query: refreshStatusQuery
          timeAggregation: 'Count'
          dimensions: [
            {
              name: 'area'
              operator: 'Include'
              values: [
                '*'
              ]
            }
            {
              name: 'problem'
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
    // One email when the problem appears and one when it clears, not one an hour.
    autoMitigate: true
    skipQueryValidation: true
    actions: {
      actionGroups: [
        actionGroup.id
      ]
    }
  }
}

output jobName string = refreshJob.name
output identityName string = refreshIdentity.name
output identityPrincipalId string = refreshIdentity.properties.principalId
