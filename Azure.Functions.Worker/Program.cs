using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Builder;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using OrderItemsReserver;

var builder = FunctionsApplication.CreateBuilder(args);

builder.Services
    .AddApplicationInsightsTelemetryWorkerService()
    .ConfigureFunctionsApplicationInsights();

builder.Services.AddSingleton<IBlobUploader, BlobUploader>();
builder.Services.AddHttpClient<IFallbackNotifier, LogicAppNotifier>(c => c.Timeout = TimeSpan.FromSeconds(30));

builder.Build().Run();
