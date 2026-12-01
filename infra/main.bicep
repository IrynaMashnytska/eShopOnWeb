// Container-based eShopOnWeb on Azure: ACR + Linux App Service plan (F1) + Web and Public API container apps
// + Azure SQL (free offer). Pushing a new image to ACR triggers a webhook that makes App Service pull it.
//
//   az group create -n rg-eshop-containers -l westeurope
//   az deployment group create -g rg-eshop-containers -f infra/main.bicep -p sqlAdminPassword=<password>

targetScope = 'resourceGroup'

param location string = resourceGroup().location

// This subscription cannot provision SQL in westeurope ("ProvisioningDisabled"), so SQL has its own region.
@description('Region for the Azure SQL server')
param sqlLocation string = 'germanywestcentral'

@description('Short unique suffix for globally unique names (ACR, web apps, SQL server)')
param suffix string = take(uniqueString(resourceGroup().id), 6)

param sqlAdminLogin string = 'eshopadmin'

@description('Azure SQL administrator password. Avoid ; and quotes: it is embedded in connection strings.')
@secure()
param sqlAdminPassword string

param webImage string = 'eshopwebmvc'
param apiImage string = 'eshoppublicapi'
param imageTag string = 'latest'

@description('Receives the fallback email when an order file cannot be uploaded')
param fallbackEmail string

var acrName = 'acreshop${suffix}'
var webAppName = 'eshop-web-${suffix}'
var apiAppName = 'eshop-api-${suffix}'
var sqlServerName = 'sql-eshop-${suffix}'
var serviceBusName = 'sb-eshop-${suffix}'
var databaseName = 'eshop'

// Derived from names (not resource outputs) because the apps reference each other: Web needs the API URL
// and the API needs the Web URL for CORS.
var webUrl = 'https://${webAppName}.azurewebsites.net/'
var apiUrl = 'https://${apiAppName}.azurewebsites.net/api/'

// Both EF contexts (catalog and identity) use the one free database: each applies its own migrations.
var sqlConnection = 'Server=tcp:${sqlServer.properties.fullyQualifiedDomainName},1433;Initial Catalog=${databaseName};User ID=${sqlAdminLogin};Password=${sqlAdminPassword};Encrypt=True;TrustServerCertificate=False;Connection Timeout=60;'

var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'

resource acr 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: acrName
  location: location
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false
  }
}

resource plan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: 'plan-eshop-${suffix}'
  location: location
  kind: 'linux'
  sku: {
    name: 'F1'
    tier: 'Free'
  }
  properties: {
    reserved: true
  }
}

resource sqlServer 'Microsoft.Sql/servers@2023-08-01-preview' = {
  name: sqlServerName
  location: sqlLocation
  properties: {
    administratorLogin: sqlAdminLogin
    administratorLoginPassword: sqlAdminPassword
    version: '12.0'
    minimalTlsVersion: '1.2'
    publicNetworkAccess: 'Enabled'
  }
}

// 0.0.0.0 is the special range that lets Azure-hosted services (the App Services) connect
resource allowAzureServices 'Microsoft.Sql/servers/firewallRules@2023-08-01-preview' = {
  parent: sqlServer
  name: 'AllowAllWindowsAzureIps'
  properties: {
    startIpAddress: '0.0.0.0'
    endIpAddress: '0.0.0.0'
  }
}

// Free offer: serverless, 100,000 vCore-seconds per month, auto-pauses when exhausted. Only one per subscription.
resource database 'Microsoft.Sql/servers/databases@2023-08-01-preview' = {
  parent: sqlServer
  name: databaseName
  location: sqlLocation
  sku: {
    name: 'GP_S_Gen5'
    tier: 'GeneralPurpose'
    family: 'Gen5'
    capacity: 1
  }
  properties: {
    useFreeLimit: true
    freeLimitExhaustionBehavior: 'AutoPause'
    autoPauseDelay: 60
    minCapacity: json('0.5')
    maxSizeBytes: 34359738368
  }
}

var commonSettings = [
  { name: 'WEBSITES_PORT', value: '8080' }
  // Starting the container includes EF migrations against a database that may be paused, so allow more than the 230s default
  { name: 'WEBSITES_CONTAINER_START_TIME_LIMIT', value: '600' }
  { name: 'WEBSITES_ENABLE_APP_SERVICE_STORAGE', value: 'false' }
  // Lets App Service receive the ACR webhook and pull the new image
  { name: 'DOCKER_ENABLE_CI', value: 'true' }
  // TLS ends at the App Service front end; without this the app sees http and redirects/cookies break
  { name: 'ASPNETCORE_FORWARDEDHEADERS_ENABLED', value: 'true' }
  { name: 'ASPNETCORE_ENVIRONMENT', value: 'Production' }
  { name: 'UseOnlyInMemoryDatabase', value: 'false' }
  { name: 'baseUrls__webBase', value: webUrl }
  { name: 'baseUrls__apiBase', value: apiUrl }
  // Web sends order messages with its managed identity (no connection string); see modules/orders.bicep
  { name: 'OrderReservations__FullyQualifiedNamespace', value: '${serviceBusName}.servicebus.windows.net' }
  { name: 'OrderReservations__QueueName', value: 'order-reservations' }
]

resource webApp 'Microsoft.Web/sites@2023-12-01' = {
  name: webAppName
  location: location
  kind: 'app,linux,container'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: 'DOCKER|${acr.properties.loginServer}/${webImage}:${imageTag}'
      acrUseManagedIdentityCreds: true
      alwaysOn: false // not available on F1
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      appSettings: commonSettings
      connectionStrings: [
        { name: 'CatalogConnection', connectionString: sqlConnection, type: 'SQLAzure' }
        { name: 'IdentityConnection', connectionString: sqlConnection, type: 'SQLAzure' }
      ]
    }
  }
}

resource apiApp 'Microsoft.Web/sites@2023-12-01' = {
  name: apiAppName
  location: location
  kind: 'app,linux,container'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      linuxFxVersion: 'DOCKER|${acr.properties.loginServer}/${apiImage}:${imageTag}'
      acrUseManagedIdentityCreds: true
      alwaysOn: false
      ftpsState: 'Disabled'
      minTlsVersion: '1.2'
      appSettings: concat(commonSettings, [
        // The Web app applies migrations and seeds the shared database; two apps doing it at once would race
        { name: 'SeedDatabase', value: 'false' }
      ])
      connectionStrings: [
        { name: 'CatalogConnection', connectionString: sqlConnection, type: 'SQLAzure' }
        { name: 'IdentityConnection', connectionString: sqlConnection, type: 'SQLAzure' }
      ]
    }
  }
}

// Container stdout/stderr and HTTP logs go to the App Service file system: `az webapp log tail`
resource webLogs 'Microsoft.Web/sites/config@2023-12-01' = {
  parent: webApp
  name: 'logs'
  properties: {
    applicationLogs: { fileSystem: { level: 'Information' } }
    httpLogs: { fileSystem: { enabled: true, retentionInDays: 3, retentionInMb: 35 } }
    detailedErrorMessages: { enabled: true }
    failedRequestsTracing: { enabled: true }
  }
}

resource apiLogs 'Microsoft.Web/sites/config@2023-12-01' = {
  parent: apiApp
  name: 'logs'
  properties: {
    applicationLogs: { fileSystem: { level: 'Information' } }
    httpLogs: { fileSystem: { enabled: true, retentionInDays: 3, retentionInMb: 35 } }
    detailedErrorMessages: { enabled: true }
    failedRequestsTracing: { enabled: true }
  }
}

// The ACR webhook authenticates to the app's Kudu endpoint with basic auth
resource webScmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2023-12-01' = {
  parent: webApp
  name: 'scm'
  properties: { allow: true }
}

resource apiScmPolicy 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2023-12-01' = {
  parent: apiApp
  name: 'scm'
  properties: { allow: true }
}

// Let each app's managed identity pull from the registry (no registry password stored anywhere)
resource webAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, webApp.id, acrPullRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: webApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource apiAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: acr
  name: guid(acr.id, apiApp.id, acrPullRoleId)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
    principalId: apiApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// Continuous deployment: a push of <image>:<tag> to ACR calls the app's Kudu webhook, which pulls and restarts it
resource webWebhook 'Microsoft.ContainerRegistry/registries/webhooks@2023-07-01' = {
  parent: acr
  name: 'webcd'
  location: location
  properties: {
    serviceUri: '${list('${webApp.id}/config/publishingcredentials', '2023-12-01').properties.scmUri}/api/registry/webhook'
    actions: [ 'push' ]
    scope: '${webImage}:${imageTag}'
    status: 'enabled'
  }
  dependsOn: [ webScmPolicy ]
}

resource apiWebhook 'Microsoft.ContainerRegistry/registries/webhooks@2023-07-01' = {
  parent: acr
  name: 'apicd'
  location: location
  properties: {
    serviceUri: '${list('${apiApp.id}/config/publishingcredentials', '2023-12-01').properties.scmUri}/api/registry/webhook'
    actions: [ 'push' ]
    scope: '${apiImage}:${imageTag}'
    status: 'enabled'
  }
  dependsOn: [ apiScmPolicy ]
}

output acrName string = acr.name
output acrLoginServer string = acr.properties.loginServer
output webAppName string = webApp.name
output apiAppName string = apiApp.name
output webUrl string = 'https://${webApp.properties.defaultHostName}'
output apiUrl string = 'https://${apiApp.properties.defaultHostName}'

module orders 'modules/orders.bicep' = {
  name: 'deploy-orders'
  params: {
    location: location
    suffix: suffix
    serviceBusName: serviceBusName
    webPrincipalId: webApp.identity.principalId
    fallbackEmail: fallbackEmail
  }
}

output serviceBusNamespace string = orders.outputs.serviceBusNamespace
output storageAccountName string = orders.outputs.storageAccountName
output functionAppName string = orders.outputs.functionAppName
output logicAppName string = orders.outputs.logicAppName
output emailSenderAddress string = orders.outputs.senderAddress
