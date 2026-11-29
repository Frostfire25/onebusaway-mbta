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

@description('Trip planner image in the registry, as repository:tag.')
param image string

@description('Optional suffix for the new revision.')
param revisionSuffix string = ''

@description('1 vCPU and 2 GiB is the smallest size that was tested and worked.')
param containerCpu string = '1.0'
param containerMemory string = '2Gi'

@description('Maximum Java heap. The loaded graph needs about 1 GB of it.')
param javaMaxHeap string = '1400m'

@description('Seconds without a request before the trip planner goes to sleep.')
@minValue(60)
param sleepAfterSeconds int = 600

@description('Custom domains already bound to the app, passed back in so a redeployment keeps them. Deploy-TripPlanner.ps1 reads them from the running app.')
param customDomains array = []

var tags = {
  project: 'onebusaway-mbta'
  purpose: 'phone-test'
  component: 'trip-planner'
}

resource environment 'Microsoft.App/managedEnvironments@2024-03-01' existing = {
  name: 'cae-${namePrefix}'
}

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: 'croba${uniqueString(resourceGroup().id)}'
}

// Already has AcrPull on the registry, granted in main.bicep.
resource appIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: 'id-${namePrefix}-app'
}

resource tripPlanner 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'ca-${namePrefix}-otp'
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
          env: [
            {
              name: 'JAVA_TOOL_OPTIONS'
              value: '-Xmx${javaMaxHeap}'
            }
            {
              name: 'TZ'
              value: 'America/New_York'
            }
          ]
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
        maxReplicas: 1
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
