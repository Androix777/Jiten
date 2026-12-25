$repoRoot = Split-Path -Parent $PSScriptRoot
$localDir = Join-Path $repoRoot '.local'
$envFile = Join-Path $localDir '.env'

function Import-LocalEnv {
    if (-not (Test-Path -LiteralPath $envFile)) {
        throw 'Local environment is not initialized. Run: .\scripts\local.ps1 init'
    }
    Get-Content -LiteralPath $envFile | ForEach-Object {
        if ($_ -match '^([^#=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
        }
    }
}
