$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$localDir = Join-Path $repoRoot '.local'
$webDir = Join-Path $repoRoot 'Jiten.Web'
$envFile = Join-Path $localDir '.env'

if (-not (Test-Path -LiteralPath $envFile)) {
    throw "Local environment is not initialized. Run: .\scripts\local.ps1 init"
}

Get-Content -LiteralPath $envFile | ForEach-Object {
    if ($_ -match '^([^#=]+)=(.*)$') {
        [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
    }
}

$env:NUXT_PUBLIC_BASE_URL = 'https://localhost:7299/api/'
$env:NUXT_SSR_BYPASS_KEY = $env:SSR_BYPASS_KEY
$env:COREPACK_HOME = Join-Path $localDir 'cache\corepack'
$env:NPM_CONFIG_CACHE = Join-Path $localDir 'cache\npm'
$pnpmStore = Join-Path $localDir 'cache\pnpm-store'

Copy-Item -LiteralPath (Join-Path $localDir 'certs\localhost.pem') -Destination (Join-Path $webDir 'localhost.pem') -Force
Copy-Item -LiteralPath (Join-Path $localDir 'certs\localhost-key.pem') -Destination (Join-Path $webDir 'localhost-key.pem') -Force

Set-Location -LiteralPath $webDir
corepack pnpm install --frozen-lockfile --store-dir $pnpmStore
corepack pnpm dev
