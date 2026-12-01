using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Microsoft.eShopWeb.ApplicationCore.Entities.OrderAggregate;
using Microsoft.eShopWeb.Web.Interfaces;

namespace Microsoft.eShopWeb.Web.Services;

public class OrderItemsReserverClient : IOrderItemsReserverClient
{
    public const string NamespaceKey = "OrderReservations:FullyQualifiedNamespace";
    public const string QueueKey = "OrderReservations:QueueName";

    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    private readonly ServiceBusSender? _sender;
    private readonly ILogger<OrderItemsReserverClient> _logger;

    public OrderItemsReserverClient(ServiceBusClient? client, IConfiguration configuration, ILogger<OrderItemsReserverClient> logger)
    {
        _logger = logger;
        var queue = configuration[QueueKey];
        if (client is not null && !string.IsNullOrWhiteSpace(queue))
        {
            _sender = client.CreateSender(queue);
        }
    }

    // Best effort: the order is already saved, so a failed hand-off must not fail the checkout.
    public async Task ReserveAsync(Order order, CancellationToken cancellationToken = default)
    {
        if (_sender is null)
        {
            _logger.LogWarning("{Key} is not configured; skipping reservation message for order {OrderId}", NamespaceKey, order.Id);
            return;
        }

        var body = new
        {
            orderId = order.Id,
            items = order.OrderItems.Select(i => new { itemId = i.ItemOrdered.CatalogItemId, quantity = i.Units })
        };

        try
        {
            var message = new ServiceBusMessage(JsonSerializer.Serialize(body, JsonOptions))
            {
                ContentType = "application/json",
                MessageId = order.Id.ToString(), // lets the queue's duplicate detection / consumers spot a resend
                Subject = "order-reservation",
            };
            await _sender.SendMessageAsync(message, cancellationToken);
            _logger.LogInformation("Queued reservation request for order {OrderId}", order.Id);
        }
        catch (Exception ex) when (ex is ServiceBusException or TaskCanceledException or InvalidOperationException)
        {
            _logger.LogError(ex, "Failed to queue reservation request for order {OrderId}", order.Id);
        }
    }
}
