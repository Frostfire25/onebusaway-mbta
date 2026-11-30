// Makes one Microsoft Entra principal an administrator of the PostgreSQL
// server. A module of its own because the resource's name is the principal's
// object ID, which for the app's identity is only known once it exists.

param serverName string

@description('Object (principal) ID of the identity.')
param principalId string

@description('Name of the PostgreSQL role to create; the identity signs in under this name.')
param principalName string

resource server 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' existing = {
  name: serverName
}

resource admin 'Microsoft.DBforPostgreSQL/flexibleServers/administrators@2024-08-01' = {
  parent: server
  name: principalId
  properties: {
    principalType: 'ServicePrincipal'
    principalName: principalName
    tenantId: subscription().tenantId
  }
}
