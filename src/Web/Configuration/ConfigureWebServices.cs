using MediatR;
using Azure.Identity;
using Azure.Messaging.ServiceBus;
using Microsoft.eShopWeb.Web.Interfaces;
using Microsoft.eShopWeb.Web.Services;

namespace Microsoft.eShopWeb.Web.Configuration;

public static class ConfigureWebServices
{
    public static IServiceCollection AddWebServices(this IServiceCollection services, IConfiguration configuration)
    {
        services.AddMediatR(cfg => 
            cfg.RegisterServicesFromAssembly(typeof(BasketViewModelService).Assembly));
        services.AddScoped<IBasketViewModelService, BasketViewModelService>();
        services.AddScoped<CatalogViewModelService>();
        services.AddScoped<ICatalogItemViewModelService, CatalogItemViewModelService>();
        services.Configure<CatalogSettings>(configuration);
        services.AddScoped<ICatalogViewModelService, CachedCatalogViewModelService>();

        // Sends order messages to Service Bus with the app's managed identity (no connection string to leak).
        // Without a namespace configured (local runs) the client is null and reservations are skipped with a warning.
        services.AddSingleton<ServiceBusClient?>(sp =>
        {
            var ns = configuration[OrderItemsReserverClient.NamespaceKey];
            return string.IsNullOrWhiteSpace(ns)
                ? null
                : new ServiceBusClient(ns, new DefaultAzureCredential());
        });
        services.AddSingleton<IOrderItemsReserverClient, OrderItemsReserverClient>();

        services.AddHttpClient<IDeliveryOrderProcessorClient, DeliveryOrderProcessorClient>(client =>
            client.Timeout = TimeSpan.FromSeconds(10));

        return services;
    }
}
