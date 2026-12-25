param(
    [Parameter(Position = 0)]
    [ValidateSet('init', 'download', 'infra', 'bootstrap', 'up', 'update', 'update-dictionaries', 'import-vocabulary', 'rebuild-wordsets', 'migrate', 'flush-redis', 'dev', 'down', 'logs', 'status', 'credentials', 'purge')]
    [string]$Command = 'status',

    [switch]$Force,

    [switch]$DryRun,

    [string]$File
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

. "$PSScriptRoot\local-env.ps1"
$composeFile = Join-Path $repoRoot 'docker-compose.local.yml'
$downloadsDir = Join-Path $localDir 'downloads'
$dictionaryDir = Join-Path $localDir 'data\dictionaries'
$uploadsDir = Join-Path $localDir 'data\uploads'
$certsDir = Join-Path $localDir 'certs'
$bootstrapMarker = Join-Path $localDir '.bootstrap-complete'

function New-Secret([int]$Bytes = 32) {
    $buffer = New-Object byte[] $Bytes
    $generator = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($buffer) } finally { $generator.Dispose() }
    $value = [Convert]::ToBase64String($buffer)
    return $value.TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function Write-Utf8NoBom([string]$Path, [string[]]$Lines) {
    [IO.File]::WriteAllLines($Path, $Lines, (New-Object Text.UTF8Encoding($false)))
}

function Initialize-LocalEnvironment {
    @($localDir, $downloadsDir, $dictionaryDir, $uploadsDir, $certsDir, (Join-Path $localDir 'cache')) | ForEach-Object {
        New-Item -ItemType Directory -Force -Path $_ | Out-Null
    }

    if (-not (Test-Path -LiteralPath $envFile)) {
        $adminPassword = "Local-$(New-Secret 18)aA1"
        $settings = @(
            'COMPOSE_PROJECT_NAME=jiten-local'
            'DB_USER=postgres'
            "DB_PASSWORD=$(New-Secret 32)"
            'DB_NAME=jiten'
            'JITEN_POSTGRES_PORT=5432'
            'JITEN_REDIS_PORT=6379'
            'JITEN_API_PORT=8080'
            'JITEN_WEB_PORT=3001'
            "JWT_SECRET=$(New-Secret 48)"
            "SSR_BYPASS_KEY=$(New-Secret 32)"
            'STORE_RAW_TEXT=true'
            # Fork-local parse-limit overrides (int.MaxValue = effectively unlimited)
            'LocalParseLimits__ReaderMaxChars=2147483647'
            'LocalParseLimits__CustomDeckMaxChars=2147483647'
            'LocalParseLimits__ThrottleBudgetPerWindow=2147483647'
            'ADMIN_EMAIL=admin@jiten.local'
            'ADMIN_USERNAME=admin'
            "ADMIN_PASSWORD=$adminPassword"
        )
        Write-Utf8NoBom $envFile $settings
        Write-Host "Created $envFile"
    }

    $sharedSettings = Join-Path $repoRoot 'Shared\sharedsettings.json'
    if (-not (Test-Path -LiteralPath $sharedSettings)) {
        Copy-Item -LiteralPath (Join-Path $repoRoot 'Shared\sharedsettings.example.json') -Destination $sharedSettings
    }

    if ($Command -notin @('dev', 'init')) { return }
    $certPath = Join-Path $certsDir 'localhost.pem'
    $keyPath = Join-Path $certsDir 'localhost-key.pem'
    if (-not (Test-Path -LiteralPath $certPath) -or -not (Test-Path -LiteralPath $keyPath)) {
        $opensslCandidates = @(
            'C:\Program Files\Git\usr\bin\openssl.exe',
            'C:\Program Files\Git\mingw64\bin\openssl.exe'
        )
        $openssl = $opensslCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $openssl) {
            throw 'OpenSSL bundled with Git was not found; cannot create a project-local HTTPS certificate.'
        }

        & $openssl req -x509 -newkey rsa:2048 -sha256 -nodes `
            -keyout $keyPath -out $certPath -days 825 `
            -subj '/CN=localhost' -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1'
        if ($LASTEXITCODE -ne 0) {
            throw "OpenSSL failed to create the local certificate (exit code $LASTEXITCODE)."
        }
    }
}

function Invoke-Compose([string[]]$ComposeArgs) {
    & docker compose --project-name jiten-local --env-file $envFile -f $composeFile @ComposeArgs
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose failed with exit code $LASTEXITCODE"
    }
}

function Backup-LocalDatabase([string]$Label) {
    $backupDir = Join-Path $localDir 'backups'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $dump = "pre-$Label-$(Get-Date -Format yyyyMMdd-HHmmss-fff).dump"
    Invoke-Compose @('exec', '-T', 'postgres', 'pg_dump', '-U', $env:DB_USER, '-d', $env:DB_NAME, '-Fc', '-f', "/tmp/$dump")
    Invoke-Compose @('exec', '-T', 'postgres', 'pg_restore', '-f', '/dev/null', "/tmp/$dump")
    Invoke-Compose @('cp', "postgres:/tmp/$dump", (Join-Path $backupDir $dump))
    Invoke-Compose @('exec', '-T', 'postgres', 'rm', '--', "/tmp/$dump")
    Write-Host "Database backup: $backupDir\$dump"
}

function Invoke-PostgresScalar([string]$Sql) {
    $output = $Sql | & docker compose --project-name jiten-local --env-file $envFile -f $composeFile `
        exec -T postgres psql -v ON_ERROR_STOP=1 -U $env:DB_USER -d $env:DB_NAME -At
    if ($LASTEXITCODE -ne 0) {
        throw "psql query failed with exit code $LASTEXITCODE"
    }
    return [string]($output | Select-Object -Last 1).Trim()
}

function Invoke-PostgresSql([string]$Sql) {
    $Sql | & docker compose --project-name jiten-local --env-file $envFile -f $composeFile `
        exec -T postgres psql -v ON_ERROR_STOP=1 -U $env:DB_USER -d $env:DB_NAME
    if ($LASTEXITCODE -ne 0) {
        throw "psql command failed with exit code $LASTEXITCODE"
    }
}

function Save-Download([string]$Uri, [string]$Destination, [switch]$Refresh, [string]$Digest) {
    if (-not $Refresh -and (Test-Path -LiteralPath $Destination)) {
        Write-Host "Already downloaded: $Destination"
        return
    }

    $partial = "$Destination.part"
    Write-Host "Downloading $Uri"
    & curl.exe --fail --location --retry 3 --output $partial $Uri
    if ($LASTEXITCODE -ne 0) {
        throw "curl failed to download $Uri (exit code $LASTEXITCODE)."
    }
    if ($Digest -and "sha256:$((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash)" -ne $Digest) {
        throw "Checksum mismatch for $Uri"
    }
    Move-Item -LiteralPath $partial -Destination $Destination -Force
}

function Expand-Gzip([string]$Source, [string]$Destination, [switch]$Refresh) {
    if (-not $Refresh -and (Test-Path -LiteralPath $Destination)) {
        Write-Host "Already extracted: $Destination"
        return
    }

    $input = [IO.File]::OpenRead($Source)
    try {
        $gzip = [IO.Compression.GzipStream]::new($input, [IO.Compression.CompressionMode]::Decompress)
        try {
            $output = [IO.File]::Create("$Destination.part")
            try { $gzip.CopyTo($output) } finally { $output.Dispose() }
        } finally { $gzip.Dispose() }
    } finally { $input.Dispose() }
    Move-Item -LiteralPath "$Destination.part" -Destination $Destination -Force
}

function Download-Dictionaries([switch]$Refresh) {
    # EDRDG currently serves these public files over HTTP; its ftp.edrdg.org HTTPS
    # endpoint presents a certificate for a different host and fails strict SNI validation.
    Save-Download 'http://ftp.edrdg.org/pub/Nihongo/JMdict.dtd' (Join-Path $downloadsDir 'JMdict.dtd') -Refresh:$Refresh
    $files = @('JMdict_e_NG', 'JMnedict.xml')
    if (-not $Refresh) { $files += 'JMdict' }
    foreach ($name in $files) {
        $path = Join-Path $downloadsDir $name
        Save-Download "http://ftp.edrdg.org/pub/Nihongo/$name.gz" "$path.gz" -Refresh:$Refresh
        Expand-Gzip "$path.gz" $path -Refresh:$Refresh
    }

    $furiganaPath = Join-Path $downloadsDir 'JmdictFurigana.json'
    if ($Refresh -or -not (Test-Path -LiteralPath $furiganaPath)) {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/Doublevil/JmdictFurigana/releases/latest'
        $asset = $release.assets | Where-Object { $_.name -match '^JmdictFurigana.*\.json$' } | Select-Object -First 1
        if (-not $asset) { throw 'Could not find JmdictFurigana JSON in the latest GitHub release.' }
        Save-Download $asset.browser_download_url $furiganaPath -Refresh:$Refresh -Digest $asset.digest
    }

    if ($Refresh -and $DryRun) { return }
    $systemDictionary = Join-Path $dictionaryDir 'system_full.dic'
    if ($Refresh -or -not (Test-Path -LiteralPath $systemDictionary)) {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/WorksApplications/SudachiDict/releases/latest'
        # Jiten uses Sudachi V0. GitHub wheels and release ZIPs switched to V1 in October 2026.
        if ($release.tag_name -notmatch '^v(\d{8})') { throw 'Unexpected SudachiDict release tag.' }
        $version = $Matches[1]
        $archive = Join-Path $downloadsDir "sudachi-dictionary-$version-v0-full.zip"
        Save-Download "https://d2ej7fkh96fzlu.cloudfront.net/sudachidict/sudachi-dictionary-$version-full.zip" $archive
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($archive)
        try {
            $entry = $zip.Entries | Where-Object Name -eq 'system_full.dic' | Select-Object -First 1
            if (-not $entry) { throw 'Missing system_full.dic in Sudachi archive.' }
            $reader = [IO.BinaryReader]::new($entry.Open())
            try { $header = [BitConverter]::ToString($reader.ReadBytes(8)) } finally { $reader.Dispose() }
            if ($header -ne '34-44-39-92-1A-01-9F-CE') { throw 'Incompatible Sudachi dictionary. Keeping current version.' }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, "$systemDictionary.part", $true)
        } finally { $zip.Dispose() }
        Move-Item -LiteralPath "$systemDictionary.part" -Destination $systemDictionary -Force
    }

    Write-Host 'Dictionary files are ready.' -ForegroundColor Green
}

function Sync-Dictionaries([switch]$Preview) {
    $cli = @('--profile', 'tools', 'run', '--rm', '--no-deps', 'cli', '--verbose', '--xml', '/imports/JMdict.dtd')
    $words = @('--sync-jmdict', '--dic', '/imports/JMdict_e_NG', '--furi', '/imports/JmdictFurigana.json')
    $names = @('--sync-jmnedict', '/imports/JMnedict.xml')
    if ($Preview) {
        # The CLI has a single --output argument, so write the reports separately.
        Invoke-Compose ($cli + $words + @('--dry-run', '--output', '/app/uploads/jmdict-sync-changes.txt'))
        Invoke-Compose ($cli + $names + @('--dry-run', '--output', '/app/uploads/jmnedict-sync-changes.txt'))
        return
    }
    # JMnedict changes the forms again after JMdict builds its redundancy graph.
    Invoke-Compose ($cli + $words + $names + '--build-form-redundancies')
    Update-WordSets
    Invoke-Compose @('--profile', 'tools', 'run', '--rm', '--no-deps', 'cli', '--flush-redis')
}

function Update-WordSets {
    # Membership is derived from the dictionary, so the set is rebuilt rather than topped up.
    # A sync can add name-range forms and deactivate others; an additive pass would keep the
    # stale ones and give new rows positions that collide with existing members.
    # Only members are replaced. The set row survives, so the user's "known" mark on it
    # (user.UserWordSetStates, keyed by SetId) is untouched.
    Invoke-PostgresSql @'
BEGIN;

INSERT INTO jiten."WordSets" ("Slug", "Name", "Description", "WordCount", "CreatedAt")
VALUES ('names', 'Names', 'All active entries imported from JMnedict.', 0, CURRENT_TIMESTAMP)
ON CONFLICT ("Slug") DO NOTHING;

DELETE FROM jiten."WordSetMembers"
WHERE "SetId" = (SELECT "SetId" FROM jiten."WordSets" WHERE "Slug" = 'names');

INSERT INTO jiten."WordSetMembers" ("SetId", "WordId", "ReadingIndex", "Position")
SELECT ws."SetId", f."WordId", f."ReadingIndex", f."Position"
FROM jiten."WordSets" ws
CROSS JOIN (
    SELECT wf."WordId",
           wf."ReadingIndex",
           (ROW_NUMBER() OVER (ORDER BY wf."WordId", wf."ReadingIndex") - 1)::integer AS "Position"
    FROM jmdict."WordForms" wf
    WHERE wf."WordId" >= 5000000
      AND wf."WordId" < 8000000
      AND wf."IsActiveInLatestSource" = TRUE
) f
WHERE ws."Slug" = 'names';

UPDATE jiten."WordSets" ws
SET "WordCount" = (SELECT COUNT(DISTINCT wsm."WordId")
                   FROM jiten."WordSetMembers" wsm
                   WHERE wsm."SetId" = ws."SetId")
WHERE ws."Slug" = 'names';

COMMIT;

SELECT ws."Slug", ws."Name", ws."WordCount", COUNT(wsm.*) AS "FormCount"
FROM jiten."WordSets" ws
LEFT JOIN jiten."WordSetMembers" wsm ON wsm."SetId" = ws."SetId"
WHERE ws."Slug" = 'names'
GROUP BY ws."Slug", ws."Name", ws."WordCount";
'@
}

function Show-Addresses {
    Write-Host "Web:      http://localhost:$($env:JITEN_WEB_PORT)"
    Write-Host "API:      http://localhost:$($env:JITEN_API_PORT)"
}

function Show-Credentials {
    Show-Addresses
    Write-Host "Email:    $($env:ADMIN_EMAIL)"
    Write-Host "Username: $($env:ADMIN_USERNAME)"
    Write-Host "Password: $($env:ADMIN_PASSWORD)"
}

Initialize-LocalEnvironment
Import-LocalEnv

if ($DryRun -and $Command -notin @('update-dictionaries', 'import-vocabulary')) {
    throw '-DryRun is supported by update-dictionaries and import-vocabulary only.'
}
if ($Command -in @('dev', 'update', 'update-dictionaries', 'import-vocabulary') -and -not (Test-Path -LiteralPath $bootstrapMarker)) {
    throw 'The database is not initialized. Run: .\scripts\local.ps1 bootstrap'
}

switch ($Command) {
    'init' {
        Show-Credentials
    }
    'download' {
        Download-Dictionaries
    }
    'infra' {
        Invoke-Compose @('up', '-d', '--build', 'postgres', 'redis')
    }
    'bootstrap' {
        if ((Test-Path -LiteralPath $bootstrapMarker) -and -not $Force) {
            Write-Host 'Bootstrap was already completed. Starting the application.'
            Invoke-Compose @('--profile', 'app', 'up', '-d', '--build')
            Show-Addresses
            break
        }

        Download-Dictionaries
        Invoke-Compose @('up', '-d', '--build', 'postgres', 'redis')
        Invoke-Compose @('--profile', 'tools', 'build', 'cli')
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--apply-migrations')

        $dictionaryState = Invoke-PostgresScalar @'
SELECT CASE
    WHEN EXISTS (SELECT 1 FROM jmdict."Words" WHERE "WordId" = 9999999) THEN 'complete'
    WHEN EXISTS (SELECT 1 FROM jmdict."Words" LIMIT 1) THEN 'partial'
    ELSE 'empty'
END;
'@
        if ($dictionaryState -eq 'empty') {
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--import', '--xml', '/imports/JMdict.dtd', '--dic', '/imports/JMdict', '--namedic', '/imports/JMnedict.xml', '--furi', '/imports/JmdictFurigana.json')
            Sync-Dictionaries
        }
        elseif ($dictionaryState -eq 'complete') {
            Write-Host 'Dictionary database is already imported and synced; skipping dictionary bootstrap.'
        }
        else {
            throw 'The dictionary database contains a partial import. Refusing to import over it; inspect or purge the local database first.'
        }

        $adminEmailSql = $env:ADMIN_EMAIL.Replace("'", "''")
        $adminExists = Invoke-PostgresScalar @"
SELECT CASE WHEN EXISTS (
    SELECT 1 FROM "user"."AspNetUsers" WHERE "NormalizedEmail" = upper('$adminEmailSql')
) THEN 'true' ELSE 'false' END;
"@
        if ($adminExists -ne 'true') {
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--register-admin', '--email', $env:ADMIN_EMAIL, '--username', $env:ADMIN_USERNAME, '--password', $env:ADMIN_PASSWORD)
        }
        else {
            Write-Host 'Local administrator already exists; skipping registration.'
        }

        Invoke-PostgresSql @"
UPDATE "user"."AspNetUsers"
SET "RateLimitTier" = 2, "AdminPremiumOverride" = TRUE
WHERE "NormalizedEmail" = upper('$adminEmailSql');
"@

        Write-Utf8NoBom $bootstrapMarker @((Get-Date -Format o))
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--build')
        Show-Credentials
    }
    'up' {
        if (-not (Test-Path -LiteralPath (Join-Path $dictionaryDir 'system_full.dic'))) {
            throw 'Dictionaries are missing. Run: .\scripts\local.ps1 bootstrap'
        }
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--build')
        Show-Addresses
    }
    'update' {
        Invoke-Compose @('--profile', 'app', '--profile', 'tools', 'build', 'api', 'web', 'cli')
        Invoke-Compose @('up', '-d', '--no-recreate', '--wait', 'postgres', 'redis')
        Backup-LocalDatabase 'update'
        Invoke-Compose @('--profile', 'app', 'stop', 'web', 'api')
        try {
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', '--no-deps', 'cli', '--verbose', '--apply-migrations')
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', '--no-deps', 'cli', '--flush-redis')
        } catch {
            Invoke-Compose @('--profile', 'app', 'start', 'api', 'web')
            throw
        }
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--no-deps', '--wait', 'api', 'web')
        Write-Host 'Update complete: migrations applied, parser cache flushed, application rebuilt.' -ForegroundColor Green
        Show-Addresses
    }
    'update-dictionaries' {
        Invoke-Compose @('up', '-d', '--no-recreate', '--wait', 'postgres', 'redis')
        Invoke-Compose @('--profile', 'tools', 'build', 'cli')
        if (-not $DryRun) { Backup-LocalDatabase 'dictionaries' }
        Download-Dictionaries -Refresh
        Sync-Dictionaries -Preview:$DryRun
        if ($DryRun) {
            Write-Host "Dry run complete. See jmdict-sync-changes.txt and jmnedict-sync-changes.txt in $uploadsDir."
            break
        }
        # A running API only reads Sudachi and the dictionary version at startup.
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--no-deps', '--force-recreate', '--wait', 'api', 'web')
        Write-Host 'JMdict, JMnedict and Sudachi updated. Application ready.' -ForegroundColor Green
    }
    'import-vocabulary' {
        if (-not $File -or -not (Test-Path -LiteralPath $File -PathType Leaf)) {
            throw 'Supply -File with a Complete Backup JSON exported with Include word readings.'
        }
        $source = (Resolve-Path -LiteralPath $File).Path
        Invoke-Compose @('up', '-d', '--no-recreate', '--wait', 'postgres', 'redis')
        $importArgs = @('--profile', 'tools', 'run', '--rm', '--no-deps',
            '-v', "${source}:/vocabulary.json:ro", 'cli', '--replace-vocabulary', '/vocabulary.json',
            '--email', $env:ADMIN_EMAIL, '--namedic', '/imports/JMnedict.xml')
        if ($DryRun) {
            Invoke-Compose ($importArgs + '--dry-run')
            break
        }
        Backup-LocalDatabase 'vocabulary'
        Invoke-Compose $importArgs
        # Reload in-memory user state and wait for the local API to become ready.
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--no-deps', '--force-recreate', '--wait', 'api')
    }
    'rebuild-wordsets' {
        Invoke-Compose @('up', '-d', '--no-recreate', '--wait', 'postgres')
        Update-WordSets
    }
    'migrate' {
        Invoke-Compose @('up', '-d', 'postgres', 'redis')
        Invoke-Compose @('--profile', 'tools', 'build', 'cli')
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--apply-migrations')
    }
    'flush-redis' {
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--flush-redis')
    }
    'dev' {
        Invoke-Compose @('up', '-d', 'postgres', 'redis')
        Start-Process powershell.exe -WorkingDirectory $repoRoot -ArgumentList '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'local-api.ps1')
        Start-Process powershell.exe -WorkingDirectory $repoRoot -ArgumentList '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'local-web.ps1')
        Write-Host 'Development API and Web terminals started.'
    }
    'down' {
        Invoke-Compose @('--profile', 'app', '--profile', 'tts', 'down', '--remove-orphans')
    }
    'logs' {
        Invoke-Compose @('--profile', 'app', 'logs', '-f', '--tail', '150')
    }
    'status' {
        Invoke-Compose @('--profile', 'app', '--profile', 'tts', 'ps')
    }
    'credentials' {
        Show-Credentials
    }
    'purge' {
        if (-not $Force) {
            throw 'This deletes the local database and containers. Re-run with: .\scripts\local.ps1 purge -Force'
        }
        Invoke-Compose @('--profile', 'app', '--profile', 'tts', 'down', '--volumes', '--remove-orphans')
        Write-Host "Docker database volume removed. Downloaded files remain in $localDir"
    }
}
