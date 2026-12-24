// The trip planner (OpenTripPlanner) as one more container app in the existing
// environment. Deployed on its own by scripts/Deploy-TripPlanner.ps1 so that
// nothing in main.bicep is redeployed: the environment, the registry and the
// identity are only referenced here, never changed.
//
// It is for testing and is meant to cost nothing when unused: with no
// requests it scales to zero replicas, and the first request starts it again.

targetScope = 'resourceGroup'

param location string = resourceGroup().location
param namePrefix string = 'oba-mbta'

@description('Added to the names of the environment and of this app; see environmentSuffix in main.bicep.')
param environmentSuffix string = '-v2'

@description('Trip planner image in the registry, as repository:tag.')
param image string

@description('Optional suffix for the new revision.')
param revisionSuffix string = ''

@description('1 vCPU and 2 GiB is the smallest size that was tested and worked.')
param containerCpu string = '1.0'
param containerMemory string = '2Gi'

@description('Most replicas at once. 2 is what the user set in the portal on 2026-12-03; a second one starts only above 50 requests at a time.')
param maxReplicas int = 2

@description('Maximum Java heap. The loaded graph needs about 0.9 GB of it.')
param javaMaxHeap string = '1400m'

@description('Java memory settings chosen for a quick start, measured at 1 vCPU; see "Start-up and memory" in the README. Without them, reading the bike share feed added four to five seconds to start-up in local tests.')
param javaStartOptions string = '-Xmn220m -XX:MetaspaceSize=128m'

@description('Seconds without a request before the trip planner goes to sleep.')
@minValue(60)
param sleepAfterSeconds int = 600

@description('Load the Application Insights agent, so trip-plan requests appear there under the role "oba-otp". Off by default: the agent makes start-up about four times longer, which pushes the wake-up from sleep past the 60 seconds the iPhone app waits.')
param enableAppInsights bool = false

@description('With the agent on, the most requests a second it records. Below this everything is kept; above it the agent samples down to this rate.')
param telemetryMaxRequestsPerSecond string = '0.5'

@description('Custom domains already bound to the app, passed back in so a redeployment keeps them. Deploy-TripPlanner.ps1 reads them from the running app.')
param customDomains array = []

var tags = {
  project: 'onebusaway-mbta'
  purpose: 'phone-test'
  component: 'trip-planner'
}

resource environment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: 'cae-${namePrefix}${environmentSuffix}'
}

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: 'croba${uniqueString(resourceGroup().id)}'
}

// Already has AcrPull on the registry, granted in main.bicep.
resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: 'id-${namePrefix}-app'
}

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: 'appi-${namePrefix}'
}

// Used only when enableAppInsights is true. The readiness probe's health
// checks are not recorded, the trip planner's own Micrometer metrics are not
// collected, and log lines are kept from warning level up. Two attribute
// names are listed because the name differs between agent versions.
var healthPathPattern = '/otp/actuators/.*'
var agentConfig = {
  sampling: {
    requestsPerSecond: json(telemetryMaxRequestsPerSecond)
    overrides: [
      {
        telemetryType: 'request'
        attributes: [
          {
            key: 'url.path'
            value: healthPathPattern
            matchType: 'regexp'
          }
        ]
        percentage: 0
      }
      {
        telemetryType: 'request'
        attributes: [
          {
            key: 'http.target'
            value: healthPathPattern
            matchType: 'regexp'
          }
        ]
        percentage: 0
      }
    ]
  }
  instrumentation: {
    logging: {
      level: 'WARN'
    }
    micrometer: {
      enabled: false
    }
  }
  preview: {
    instrumentation: {
      // The trip planner's web server; without this no requests are recorded.
      grizzly: {
        enabled: true
      }
    }
  }
}

var agentEnv = [
  {
    name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
    secretRef: 'appinsights-connection-string'
  }
  {
    name: 'APPLICATIONINSIGHTS_ROLE_NAME'
    value: 'oba-otp'
  }
  {
    name: 'APPLICATIONINSIGHTS_CONFIGURATION_CONTENT'
    value: string(agentConfig)
  }
]

resource tripPlanner 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'ca-${namePrefix}-otp${environmentSuffix}'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${appIdentity.id}': {}
    }
  }
  properties: {
    managedEnvironmentId: environment.id
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: 8080
        transport: 'auto'
        allowInsecure: false
        customDomains: empty(customDomains) ? null : customDomains
      }
      registries: [
        {
          server: registry.properties.loginServer
          identity: appIdentity.id
        }
      ]
      secrets: enableAppInsights ? [
        {
          name: 'appinsights-connection-string'
          value: appInsights.properties.ConnectionString
        }
      ] : []
    }
    template: {
      revisionSuffix: empty(revisionSuffix) ? null : revisionSuffix
      containers: [
        {
          name: 'otp'
          image: '${registry.properties.loginServer}/${image}'
          resources: {
            cpu: json(containerCpu)
            memory: containerMemory
          }
          env: concat([
            {
              name: 'JAVA_TOOL_OPTIONS'
              value: '-Xmx${javaMaxHeap} ${javaStartOptions}${enableAppInsights ? ' -javaagent:/opt/appinsights/applicationinsights-agent.jar' : ''}'
            }
            {
              name: 'TZ'
              value: 'America/New_York'
            }
          ], enableAppInsights ? agentEnv : [])
          // No startup probe is set on purpose. Loading the graph takes over
          // a minute, and Azure's default startup probe (the port opening,
          // tried for 240 seconds) allows longer than a custom one may.
          probes: [
            {
              type: 'Readiness'
              httpGet: {
                path: '/otp/actuators/health'
                port: 8080
              }
              periodSeconds: 5
              timeoutSeconds: 3
              failureThreshold: 3
            }
          ]
        }
      ]
      scale: {
        // Zero replicas means nothing is billed. Any request wakes it.
        minReplicas: 0
        maxReplicas: maxReplicas
        cooldownPeriod: sleepAfterSeconds
        rules: [
          {
            name: 'http'
            http: {
              metadata: {
                concurrentRequests: '50'
              }
            }
          }
        ]
      }
    }
  }
}

output appName string = tripPlanner.name
output fqdn string = tripPlanner.properties.configuration.ingress.fqdn
output domainVerificationId string = tripPlanner.properties.customDomainVerificationId
