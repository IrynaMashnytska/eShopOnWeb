using System.Text;
using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Azure.Storage.Blobs;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;
using OrderItemsReserver.Models;

namespace OrderItemsReserver;

public class OrderItemsReserverFunction
{
    public const int MaxUploadAttempts = 3;

    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web) { WriteIndented = true };

    private readonly IBlobUploader _uploader;
    private readonly IFallbackNotifier _notifier;
    private readonly ILogger<OrderItemsReserverFunction> _logger;

    public OrderItemsReserverFunction(IBlobUploader uploader, IFallbackNotifier notifier, ILogger<OrderItemsReserverFunction> logger)
    {
        _uploader = uploader;
        _notifier = notifier;
        _logger = logger;
    }

    [Function("OrderItemsReserver")]
    public async Task Run(
        [ServiceBusTrigger("%OrderQueueName%", Connection = "ServiceBusConnection")] ServiceBusReceivedMessage message,
        CancellationToken cancellationToken)
    {
        var body = message.Body.ToString();

        OrderRequest? order;
        try
        {
            order = JsonSerializer.Deserialize<OrderRequest>(body, JsonOptions);
        }
        catch (JsonException ex)
        {
            // A malformed message can never succeed, so email it instead of letting the queue redeliver it
            _logger.LogError(ex, "Malformed order message {MessageId}", message.MessageId);
            await _notifier.NotifyAsync(null, body, $"Malformed message: {ex.Message}", cancellationToken);
            return;
        }

        if (order is null || order.OrderId <= 0 || order.Items.Count == 0
            || order.Items.Any(i => i.ItemId <= 0 || i.Quantity <= 0))
        {
            _logger.LogError("Invalid order message {MessageId}", message.MessageId);
            await _notifier.NotifyAsync(order?.OrderId, body, "Order must have a positive orderId and items with positive itemId and quantity.", cancellationToken);
            return;
        }

        var blobName = $"order-{order.OrderId}.json";
        var json = JsonSerializer.Serialize(order, JsonOptions);

        Exception? last = null;
        for (var attempt = 1; attempt <= MaxUploadAttempts; attempt++)
        {
            try
            {
                await _uploader.UploadAsync(blobName, json, cancellationToken);
                _logger.LogInformation("Uploaded {Blob} on attempt {Attempt}", blobName, attempt);
                return;
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                last = ex;
                _logger.LogWarning(ex, "Upload of {Blob} failed (attempt {Attempt} of {Max})", blobName, attempt, MaxUploadAttempts);
                if (attempt < MaxUploadAttempts)
                {
                    await Task.Delay(TimeSpan.FromSeconds(Math.Pow(2, attempt)), cancellationToken); // 2s, 4s
                }
            }
        }

        // All attempts failed: email the order details. If even the email cannot be sent, throw so the message
        // goes back to the queue (and eventually the dead-letter queue) rather than being lost.
        _logger.LogError(last, "Giving up on {Blob} after {Max} attempts; sending fallback email", blobName, MaxUploadAttempts);
        await _notifier.NotifyAsync(order.OrderId, json, last?.Message ?? "unknown error", cancellationToken);
    }
}

public interface IBlobUploader
{
    Task UploadAsync(string blobName, string content, CancellationToken cancellationToken);
}

public class BlobUploader : IBlobUploader
{
    public async Task UploadAsync(string blobName, string content, CancellationToken cancellationToken)
    {
        // Read per call so a changed app setting takes effect on the next message
        var connection = Environment.GetEnvironmentVariable("BlobStorageConnection")
            ?? throw new InvalidOperationException("BlobStorageConnection is not configured");
        var container = Environment.GetEnvironmentVariable("OrderContainerName") ?? "orders";

        // Retries are done by the caller (3 attempts), so the SDK's own retries are off to keep the count exact
        var options = new BlobClientOptions { Retry = { MaxRetries = 0, NetworkTimeout = TimeSpan.FromSeconds(30) } };
        var client = new BlobContainerClient(connection, container, options);
        using var stream = new MemoryStream(Encoding.UTF8.GetBytes(content));
        await client.GetBlobClient(blobName).UploadAsync(stream, overwrite: true, cancellationToken);
    }
}

public interface IFallbackNotifier
{
    Task NotifyAsync(int? orderId, string details, string error, CancellationToken cancellationToken);
}

public class LogicAppNotifier : IFallbackNotifier
{
    private readonly HttpClient _http;
    private readonly ILogger<LogicAppNotifier> _logger;

    public LogicAppNotifier(HttpClient http, ILogger<LogicAppNotifier> logger)
    {
        _http = http;
        _logger = logger;
    }

    public async Task NotifyAsync(int? orderId, string details, string error, CancellationToken cancellationToken)
    {
        var url = Environment.GetEnvironmentVariable("FallbackLogicAppUrl")
            ?? throw new InvalidOperationException("FallbackLogicAppUrl is not configured");

        var payload = new { orderId = orderId ?? 0, error, details };
        // Serialised to a string first so the request has a Content-Length: the Logic App request trigger drops
        // the body of a chunked request, which is what PostAsJsonAsync sends.
        using var content = new StringContent(System.Text.Json.JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
        var response = await _http.PostAsync(url, content, cancellationToken);
        response.EnsureSuccessStatusCode();
        _logger.LogInformation("Fallback email requested for order {OrderId}", orderId);
    }
}
