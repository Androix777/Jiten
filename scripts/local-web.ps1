$ErrorActionPreference = 'Stop'

. "$PSScriptRoot\local-env.ps1"
Import-LocalEnv
$webDir = Join-Path $repoRoot 'Jiten.Web'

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
