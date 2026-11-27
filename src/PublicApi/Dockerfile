# Build from the repository root (the folder with the .sln file):
#   docker build -t eshoppublicapi -f src/PublicApi/Dockerfile .
FROM mcr.microsoft.com/dotnet/sdk:8.0 AS build
WORKDIR /src

# Copy project files first so the restore layer is cached until a dependency changes
COPY global.json Directory.Packages.props ./
COPY src/BlazorShared/BlazorShared.csproj src/BlazorShared/
COPY src/ApplicationCore/ApplicationCore.csproj src/ApplicationCore/
COPY src/Infrastructure/Infrastructure.csproj src/Infrastructure/
COPY src/PublicApi/PublicApi.csproj src/PublicApi/
RUN dotnet restore src/PublicApi/PublicApi.csproj

COPY src src
RUN dotnet publish src/PublicApi/PublicApi.csproj -c Release -o /app/publish --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:8.0 AS final
WORKDIR /app
COPY --from=build /app/publish .
ENV ASPNETCORE_HTTP_PORTS=8080
EXPOSE 8080
USER $APP_UID
ENTRYPOINT ["dotnet", "PublicApi.dll"]
