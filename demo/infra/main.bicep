// The library tools test bench on Azure Container Apps: a Chainlit chat with a Microsoft Agent
// Framework agent that calls the library tools MCP server in API Management.
// - Sign-in: Container Apps authentication with Microsoft Entra ID (people in your tenant only).
//   No client secret: sign-in uses the ID token flow.
// - The app's managed identity gets the Tools.Read role on the library tools app, AcrPull on the
//   registry, and (optionally) the model through a Foundry or Azure OpenAI account in this group.
// Deploy into a resource group that has the container registry:
//   az deployment group create -g <rg> -f demo/infra/main.bicep -p image=<registry>.azurecr.io/library-tools-demo:<tag> ...
extension microsoftGraphV1

param location string = resourceGroup().location
@description('Name of the container app; also used for the other resources.')
param name string = 'library-tools-demo'
@description('Existing container registry in this resource group, holding the image.')
param registryName string
@description('The image, for example <registry>.azurecr.io/library-tools-demo:1.')
param image string
@description('The MCP server: https://<apim>.azure-api.net/library-tools/mcp')
param mcpUrl string
@description('Application (client) ID of the library tools app registration (the one with the Tools.Read role).')
param toolsAppId string
@description('Model endpoint: a Foundry or Azure OpenAI account (https://<account>.openai.azure.com), or your AI gateway.')
param modelEndpoint string
@description('Model deployment name. It needs tool calling.')
param modelDeployment string
@description('Optional Foundry or Azure OpenAI account in this resource group: the app gets the Cognitive Services OpenAI User role on it. Leave empty when the model is reached through a gateway that grants access another way.')
param modelAccountName string = ''
@description('Start each chat with EBSCO LinkIQ switched on.')
param ebscoOn bool = false

var token = take(uniqueString(resourceGroup().id, name), 8)
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
var openAiUserRoleId = '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' existing = {
  name: registryName
}

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${name}'
  location: location
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, identity.id, acrPullRoleId)
  scope: registry
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

resource modelAccount 'Microsoft.CognitiveServices/accounts@2025-06-01' existing = if (!empty(modelAccountName)) {
  name: empty(modelAccountName) ? 'none' : modelAccountName
}

resource modelAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(modelAccountName)) {
  name: guid(resourceGroup().id, modelAccountName, identity.id, openAiUserRoleId)
  scope: modelAccount
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', openAiUserRoleId)
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

// The Tools.Read role on the library tools, for the app's identity.
resource toolsPrincipal 'Microsoft.Graph/servicePrincipals@v1.0' existing = {
  appId: toolsAppId
}

resource toolsRole 'Microsoft.Graph/appRoleAssignedTo@v1.0' = {
  appRoleId: filter(toolsPrincipal.appRoles, role => role.value == 'Tools.Read')[0].id
  principalId: identity.properties.principalId
  resourceId: toolsPrincipal.id
}

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${name}'
  location: location
  properties: { sku: { name: 'PerGB2018' }, retentionInDays: 30 }
}

resource appEnv 'Microsoft.App/managedEnvironments@2024-03-01' = {
  name: 'cae-${name}'
  location: location
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: logs.properties.customerId
        sharedKey: logs.listKeys().primarySharedKey
      }
    }
  }
}

var fqdn = '${name}.${appEnv.properties.defaultDomain}'

// Sign-in for people: an app registration for the ID token flow, no secret.
resource signIn 'Microsoft.Graph/applications@v1.0' = {
  uniqueName: '${name}-${token}'
  displayName: 'Library tools test bench (${token})'
  signInAudience: 'AzureADMyOrg'
  owners: { relationships: [ deployer().objectId ] }
  web: {
    redirectUris: [ 'https://${fqdn}/.auth/login/aad/callback' ]
    implicitGrantSettings: { enableIdTokenIssuance: true }
  }
}

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: name
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity.id}': {} }
  }
  properties: {
    environmentId: appEnv.id
    configuration: {
      ingress: { external: true, targetPort: 8000, transport: 'auto', allowInsecure: false }
      registries: [ { server: registry.properties.loginServer, identity: identity.id } ]
    }
    template: {
      containers: [
        {
          name: 'chainlit'
          image: image
          resources: { cpu: json('0.5'), memory: '1Gi' }
          env: [
            { name: 'MCP_URL', value: mcpUrl }
            { name: 'TOOLS_SCOPE', value: '${toolsAppId}/.default' }
            { name: 'MODEL_ENDPOINT', value: modelEndpoint }
            { name: 'MODEL_DEPLOYMENT', value: modelDeployment }
            { name: 'EBSCO_ON', value: ebscoOn ? 'true' : 'false' }
            { name: 'AZURE_CLIENT_ID', value: identity.properties.clientId }
          ]
        }
      ]
      // One replica keeps each chat's connection on the same instance; none when idle.
      scale: { minReplicas: 0, maxReplicas: 1 }
    }
  }
  dependsOn: [ acrPull, toolsRole, modelAccess ]
}

resource auth 'Microsoft.App/containerApps/authConfigs@2024-03-01' = {
  parent: app
  name: 'current'
  properties: {
    platform: { enabled: true }
    globalValidation: {
      unauthenticatedClientAction: 'RedirectToLoginPage'
      redirectToProvider: 'azureactivedirectory'
    }
    identityProviders: {
      azureActiveDirectory: {
        enabled: true
        registration: {
          clientId: signIn.appId
          openIdIssuer: '${environment().authentication.loginEndpoint}${tenant().tenantId}/v2.0'
        }
        validation: { allowedAudiences: [ signIn.appId ] }
      }
    }
  }
}

output url string = 'https://${fqdn}'
