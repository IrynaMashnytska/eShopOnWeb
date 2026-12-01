// Order reservation pipeline: Web -> Service Bus queue -> OrderItemsReserver function -> Blob Storage.
// If the function cannot upload the file after 3 attempts it calls a Logic App, which emails the order details.

targetScope = 'resourceGroup'

param location string
param suffix string
param tags object = {}

@description('Principal ID of the Web app managed identity; it sends the order messages')
param webPrincipalId string

@description('Where the fallback emails go')
param fallbackEmail string

param queueName string = 'order-reservations'
param containerName string = 'orders'

@description('Passed in from main.bicep because the Web app settings need the name before this module deploys')
param serviceBusName string
var storageName = 'steshop${suffix}'
var functionAppName = 'func-eshop-orders-${suffix}'
var logicAppName = 'logic-eshop-orderfallback-${suffix}'
var emailServiceName = 'email-eshop-${suffix}'
var communicationName = 'acs-eshop-${suffix}'

var serviceBusSenderRole = '69a216fc-b8fb-44d8-bc22-1f3c2cd27a39'
var serviceBusReceiverRole = '4f6d3b9b-027b-4f4c-9142-0e5a2a2247e0'
var emailOwnerRole = '09976791-48a7-449e-bb21-39d1a415f350'

// ---------- Service Bus ----------
// A queue, not Event Grid or Event Hub: one consumer, each order must be processed once, and failures need
// a durable retry and dead-letter path.
resource serviceBus 'Microsoft.ServiceBus/namespaces@2022-10-01-preview' = {
  name: serviceBusName
  location: location
  tags: tags
  sku: { name: 'Basic', tier: 'Basic' }
  properties: {
    disableLocalAuth: true // only managed identities can send or receive
    minimumTlsVersion: '1.2'
  }
}

resource queue 'Microsoft.ServiceBus/namespaces/queues@2022-10-01-preview' = {
  parent: serviceBus
  name: queueName
  properties: {
    lockDuration: 'PT2M'
    maxDeliveryCount: 5
    defaultMessageTimeToLive: 'P1D'
    deadLetteringOnMessageExpiration: true
  }
}

resource webSender 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: serviceBus
  name: guid(serviceBus.id, webPrincipalId, serviceBusSenderRole)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', serviceBusSenderRole)
    principalId: webPrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource functionReceiver 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: serviceBus
  name: guid(serviceBus.id, functionApp.id, serviceBusReceiverRole)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', serviceBusReceiverRole)
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---------- Storage ----------
resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageName
  location: location
  tags: tags
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    allowBlobPublicAccess: false
    supportsHttpsTrafficOnly: true
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource ordersContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: containerName
}

var storageConnection = 'DefaultEndpointsProtocol=https;AccountName=${storage.name};AccountKey=${storage.listKeys().keys[0].value};EndpointSuffix=${environment().suffixes.storage}'

// ---------- Monitoring ----------
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-eshop-${suffix}'
  location: location
  tags: tags
  properties: {
    sku: { name: 'PerGB2018' }
    retentionInDays: 30
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-eshop-${suffix}'
  location: location
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logs.id
  }
}

// ---------- Email (Azure Communication Services, Azure-managed domain) ----------
resource emailService 'Microsoft.Communication/emailServices@2023-04-01' = {
  name: emailServiceName
  location: 'global'
  tags: tags
  properties: { dataLocation: 'Europe' }
}

resource emailDomain 'Microsoft.Communication/emailServices/domains@2023-04-01' = {
  parent: emailService
  name: 'AzureManagedDomain'
  location: 'global'
  properties: { domainManagement: 'AzureManaged' }
}

resource communication 'Microsoft.Communication/communicationServices@2023-04-01' = {
  name: communicationName
  location: 'global'
  tags: tags
  properties: {
    dataLocation: 'Europe'
    linkedDomains: [ emailDomain.id ]
  }
}

// ---------- Logic App: fallback email ----------
resource logicApp 'Microsoft.Logic/workflows@2019-05-01' = {
  name: logicAppName
  location: location
  tags: tags
  identity: { type: 'SystemAssigned' }
  properties: {
    state: 'Enabled'
    definition: {
      '$schema': 'https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#'
      contentVersion: '1.0.0.0'
      triggers: {
        manual: {
          type: 'Request'
          kind: 'Http'
          inputs: {
            schema: {
              type: 'object'
              properties: {
                orderId: { type: 'integer' }
                error: { type: 'string' }
                details: { type: 'string' }
              }
            }
          }
        }
      }
      actions: {
        Send_email: {
          type: 'Http'
          runAfter: {}
          inputs: {
            method: 'POST'
            uri: 'https://${communication.properties.hostName}/emails:send?api-version=2023-03-31'
            headers: { 'Content-Type': 'application/json' }
            authentication: {
              type: 'ManagedServiceIdentity'
              audience: 'https://communication.azure.com/'
            }
            body: {
              senderAddress: 'DoNotReply@${emailDomain.properties.mailFromSenderDomain}'
              recipients: { to: [ { address: fallbackEmail } ] }
              content: {
                subject: 'eShopOnWeb: order @{triggerBody()?[\'orderId\']} was not uploaded to Blob Storage'
                plainText: 'The order request file could not be created after 3 attempts.\n\nError: @{triggerBody()?[\'error\']}\n\nOrder details:\n@{triggerBody()?[\'details\']}'
              }
            }
          }
        }
      }
    }
  }
}

resource logicEmailAccess 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: communication
  name: guid(communication.id, logicApp.id, emailOwnerRole)
  properties: {
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', emailOwnerRole)
    principalId: logicApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// ---------- Function app (Windows Consumption: Azure rejects Linux Consumption in a group that already holds Linux App Service apps) ----------
resource functionPlan 'Microsoft.Web/serverfarms@2023-12-01' = {
  name: 'plan-eshop-func-${suffix}'
  location: location
  tags: tags
  kind: 'functionapp'
  sku: { name: 'Y1', tier: 'Dynamic' }
  properties: { reserved: false }
}

resource functionApp 'Microsoft.Web/sites@2023-12-01' = {
  name: functionAppName
  location: location
  tags: tags
  kind: 'functionapp'
  identity: { type: 'SystemAssigned' }
  properties: {
    serverFarmId: functionPlan.id
    httpsOnly: true
    siteConfig: {
      netFrameworkVersion: 'v8.0'
      minTlsVersion: '1.2'
      ftpsState: 'Disabled'
      appSettings: [
        { name: 'FUNCTIONS_EXTENSION_VERSION', value: '~4' }
        { name: 'FUNCTIONS_WORKER_RUNTIME', value: 'dotnet-isolated' }
        { name: 'WEBSITE_RUN_FROM_PACKAGE', value: '1' }
        { name: 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING', value: storageConnection }
        { name: 'WEBSITE_CONTENTSHARE', value: toLower(functionAppName) }
        { name: 'AzureWebJobsStorage', value: storageConnection }
        { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', value: insights.properties.ConnectionString }
        // Identity-based trigger connection: no Service Bus key exists (local auth is disabled)
        { name: 'ServiceBusConnection__fullyQualifiedNamespace', value: '${serviceBus.name}.servicebus.windows.net' }
        { name: 'OrderQueueName', value: queueName }
        // Kept apart from AzureWebJobsStorage so a wrong value only breaks order uploads, not the host
        { name: 'BlobStorageConnection', value: storageConnection }
        { name: 'OrderContainerName', value: containerName }
        { name: 'FallbackLogicAppUrl', value: listCallbackUrl('${logicApp.id}/triggers/manual', '2019-05-01').value }
      ]
    }
  }
}

output serviceBusNamespace string = '${serviceBus.name}.servicebus.windows.net'
output queueName string = queue.name
output storageAccountName string = storage.name
output ordersContainer string = ordersContainer.name
output functionAppName string = functionApp.name
output logicAppName string = logicApp.name
output senderAddress string = 'DoNotReply@${emailDomain.properties.mailFromSenderDomain}'
