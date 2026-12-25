$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\local-env.ps1"
Import-LocalEnv

$env:ConnectionStrings__JitenDatabase = "Host=localhost;Port=$($env:JITEN_POSTGRES_PORT);Database=$($env:DB_NAME);Username=$($env:DB_USER);Password=$($env:DB_PASSWORD);Timeout=300;CommandTimeout=300"
$env:ConnectionStrings__Redis = "localhost:$($env:JITEN_REDIS_PORT)"
$env:DictionaryPath = Join-Path $localDir 'data\dictionaries\system_full.dic'
$env:StaticFilesPath = Join-Path $localDir 'data\uploads'
$env:UseBunnyCdn = 'false'
$env:OpenTelemetry__EnableConsoleExporter = 'false'
$env:OpenTelemetry__EnableOtlpExporter = 'false'
$env:DOTNET_ENVIRONMENT = 'Local'
$env:ASPNETCORE_Kestrel__Certificates__Default__Path = Join-Path $localDir 'certs\localhost.pem'
$env:ASPNETCORE_Kestrel__Certificates__Default__KeyPath = Join-Path $localDir 'certs\localhost-key.pem'
$env:NUGET_PACKAGES = Join-Path $localDir 'cache\nuget'

Set-Location -LiteralPath $repoRoot
dotnet watch --project Jiten.Api/Jiten.Api.csproj --urls "https://localhost:7299"
