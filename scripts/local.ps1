param(
    [Parameter(Position = 0)]
    [ValidateSet('init', 'download', 'infra', 'bootstrap', 'up', 'update', 'update-dictionaries', 'rebuild-wordsets', 'migrate', 'flush-redis', 'dev', 'down', 'logs', 'status', 'credentials', 'purge')]
    [string]$Command = 'status',

    [switch]$Force,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$repoRoot = Split-Path -Parent $PSScriptRoot
$localDir = Join-Path $repoRoot '.local'
$envFile = Join-Path $localDir '.env'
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

function Import-LocalEnv {
    Initialize-LocalEnvironment
    Get-Content -LiteralPath $envFile | ForEach-Object {
        if ($_ -match '^([^#=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
        }
    }
}

function Invoke-Compose([string[]]$ComposeArgs) {
    & docker compose --project-name jiten-local --env-file $envFile -f $composeFile @ComposeArgs
    if ($LASTEXITCODE -ne 0) {
        throw "docker compose failed with exit code $LASTEXITCODE"
    }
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

function Save-Download([string]$Uri, [string]$Destination) {
    if (Test-Path -LiteralPath $Destination) {
        Write-Host "Already downloaded: $Destination"
        return
    }

    $partial = "$Destination.part"
    Write-Host "Downloading $Uri"
    & curl.exe --fail --location --retry 3 --output $partial $Uri
    if ($LASTEXITCODE -ne 0) {
        throw "curl failed to download $Uri (exit code $LASTEXITCODE)."
    }
    Move-Item -LiteralPath $partial -Destination $Destination -Force
}

function Expand-Gzip([string]$Source, [string]$Destination) {
    if (Test-Path -LiteralPath $Destination) {
        Write-Host "Already extracted: $Destination"
        return
    }

    $input = [IO.File]::OpenRead($Source)
    try {
        $gzip = [IO.Compression.GzipStream]::new($input, [IO.Compression.CompressionMode]::Decompress)
        try {
            $output = [IO.File]::Create($Destination)
            try { $gzip.CopyTo($output) } finally { $output.Dispose() }
        } finally { $gzip.Dispose() }
    } finally { $input.Dispose() }
}

function New-BootstrapJmDict([string]$Source, [string]$Destination) {
    if (Test-Path -LiteralPath $Destination) {
        Write-Host "Already prepared: $Destination"
        return
    }

    $partial = "$Destination.part"
    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force
    }

    $utf8NoBom = New-Object Text.UTF8Encoding($false)
    $reader = New-Object IO.StreamReader($Source, [Text.Encoding]::UTF8, $true)
    try {
        $writer = New-Object IO.StreamWriter($partial, $false, $utf8NoBom)
        try {
            $targetEntry = $false
            $readingBlock = $null
            $removed = 0
            $duplicateText = -join ([char]0x3067, [char]0x308E, [char]0x3067, [char]0x308E)
            $duplicateReading = "<reb>$duplicateText</reb>"

            while (($line = $reader.ReadLine()) -ne $null) {
                $trimmed = $line.Trim()

                if ($readingBlock -ne $null) {
                    [void]$readingBlock.Add($line)
                    if ($trimmed -eq '</r_ele>') {
                        $isDuplicate = $targetEntry -and ($readingBlock -contains $duplicateReading)
                        if ($isDuplicate) {
                            $removed++
                        }
                        else {
                            foreach ($blockLine in $readingBlock) { $writer.WriteLine($blockLine) }
                        }
                        $readingBlock = $null
                    }
                    continue
                }

                if ($trimmed -eq '<ent_seq>2857539</ent_seq>') {
                    $targetEntry = $true
                }

                if ($trimmed -eq '<r_ele>') {
                    $readingBlock = New-Object 'Collections.Generic.List[string]'
                    [void]$readingBlock.Add($line)
                    continue
                }

                $writer.WriteLine($line)
                if ($trimmed -eq '</entry>') { $targetEntry = $false }
            }

            if ($readingBlock -ne $null) {
                throw 'Unexpected end of JMdict inside an r_ele block.'
            }
            if ($removed -ne 1) {
                throw "Expected to remove exactly one duplicate reading from JMdict entry 2857539, removed $removed."
            }
        }
        finally { $writer.Dispose() }
    }
    finally { $reader.Dispose() }

    Move-Item -LiteralPath $partial -Destination $Destination
    Write-Host "Prepared bootstrap JMdict: removed one normalized duplicate reading from entry 2857539."
}

function Download-Dictionaries {
    Import-LocalEnv

    # EDRDG currently serves these public files over HTTP; its ftp.edrdg.org HTTPS
    # endpoint presents a certificate for a different host and fails strict SNI validation.
    Save-Download 'http://ftp.edrdg.org/pub/Nihongo/JMdict.dtd' (Join-Path $downloadsDir 'JMdict.dtd')
    Save-Download 'http://ftp.edrdg.org/pub/Nihongo/JMdict.gz' (Join-Path $downloadsDir 'JMdict.gz')
    Save-Download 'http://ftp.edrdg.org/pub/Nihongo/JMdict_e_NG.gz' (Join-Path $downloadsDir 'JMdict_e_NG.gz')
    Save-Download 'http://ftp.edrdg.org/pub/Nihongo/JMnedict.xml.gz' (Join-Path $downloadsDir 'JMnedict.xml.gz')
    Expand-Gzip (Join-Path $downloadsDir 'JMdict.gz') (Join-Path $downloadsDir 'JMdict')
    Expand-Gzip (Join-Path $downloadsDir 'JMdict_e_NG.gz') (Join-Path $downloadsDir 'JMdict_e_NG')
    Expand-Gzip (Join-Path $downloadsDir 'JMnedict.xml.gz') (Join-Path $downloadsDir 'JMnedict.xml')
    New-BootstrapJmDict (Join-Path $downloadsDir 'JMdict') (Join-Path $downloadsDir 'JMdict.bootstrap')

    $furiganaPath = Join-Path $downloadsDir 'JmdictFurigana.json'
    if (-not (Test-Path -LiteralPath $furiganaPath)) {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/Doublevil/JmdictFurigana/releases/latest'
        $asset = $release.assets | Where-Object { $_.name -match '^JmdictFurigana.*\.json$' } | Select-Object -First 1
        if (-not $asset) { throw 'Could not find JmdictFurigana JSON in the latest GitHub release.' }
        Save-Download $asset.browser_download_url $furiganaPath
    }

    $systemDictionary = Join-Path $dictionaryDir 'system_full.dic'
    if (-not (Test-Path -LiteralPath $systemDictionary)) {
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/WorksApplications/SudachiDict/releases/latest'
        $asset = $release.assets | Where-Object { $_.name -match '^sudachidict_full-.*\.whl$' } | Select-Object -First 1
        if (-not $asset) { throw 'Could not find the full Sudachi dictionary wheel in the latest GitHub release.' }
        $wheelPath = Join-Path $downloadsDir $asset.name
        Save-Download $asset.browser_download_url $wheelPath
        $extractDir = Join-Path $localDir "tmp\sudachi-$($release.tag_name)"
        if (-not (Test-Path -LiteralPath $extractDir)) {
            New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::ExtractToDirectory($wheelPath, $extractDir)
        }
        $dictionary = Get-ChildItem -LiteralPath $extractDir -Recurse -File | Where-Object { $_.Name -in @('system.dic', 'system_full.dic') } | Select-Object -First 1
        if (-not $dictionary) { throw 'system.dic was not found in the downloaded Sudachi wheel.' }
        Copy-Item -LiteralPath $dictionary.FullName -Destination $systemDictionary
    }

    Write-Host 'Dictionary files are ready.' -ForegroundColor Green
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

function Show-Credentials {
    Import-LocalEnv
    Write-Host "Web:      http://localhost:$($env:JITEN_WEB_PORT)"
    Write-Host "API:      http://localhost:$($env:JITEN_API_PORT)"
    Write-Host "Email:    $($env:ADMIN_EMAIL)"
    Write-Host "Username: $($env:ADMIN_USERNAME)"
    Write-Host "Password: $($env:ADMIN_PASSWORD)"
}

Import-LocalEnv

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
            Show-Credentials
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
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--import', '--xml', '/imports/JMdict.dtd', '--dic', '/imports/JMdict.bootstrap', '--namedic', '/imports/JMnedict.xml', '--furi', '/imports/JmdictFurigana.json')
            Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--sync-jmdict', '--xml', '/imports/JMdict.dtd', '--dic', '/imports/JMdict_e_NG', '--furi', '/imports/JmdictFurigana.json')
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
        Show-Credentials
    }
    'update' {
        if (-not (Test-Path -LiteralPath $bootstrapMarker)) {
            throw 'The database is not initialized. Run: .\scripts\local.ps1 bootstrap'
        }

        Invoke-Compose @('up', '-d', '--build', 'postgres', 'redis')
        Invoke-Compose @('--profile', 'tools', 'build', 'cli')
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--apply-migrations')
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--flush-redis')
        Invoke-Compose @('--profile', 'app', 'up', '-d', '--build')
        Write-Host 'Update complete: migrations applied, parser cache flushed, application rebuilt.' -ForegroundColor Green
        Show-Credentials
    }
    'update-dictionaries' {
        # Every download helper skips a file that is already on disk, so refreshing has to
        # begin by deleting what it intends to replace.
        $stale = @(
            (Join-Path $downloadsDir 'JMdict.dtd')
            (Join-Path $downloadsDir 'JMdict.gz')
            (Join-Path $downloadsDir 'JMdict')
            (Join-Path $downloadsDir 'JMdict.bootstrap')
            (Join-Path $downloadsDir 'JMdict_e_NG.gz')
            (Join-Path $downloadsDir 'JMdict_e_NG')
            (Join-Path $downloadsDir 'JMnedict.xml.gz')
            (Join-Path $downloadsDir 'JMnedict.xml')
            (Join-Path $downloadsDir 'JmdictFurigana.json')
            (Join-Path $dictionaryDir 'system_full.dic')
        )
        foreach ($path in $stale) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        if (Test-Path -LiteralPath $downloadsDir) {
            Get-ChildItem -LiteralPath $downloadsDir -Filter 'sudachidict_full-*.whl' | Remove-Item -Force
        }
        $sudachiExtractDir = Join-Path $localDir 'tmp'
        if (Test-Path -LiteralPath $sudachiExtractDir) { Remove-Item -LiteralPath $sudachiExtractDir -Recurse -Force }

        Download-Dictionaries

        Invoke-Compose @('up', '-d', 'postgres', 'redis')
        Invoke-Compose @('--profile', 'tools', 'build', 'cli')

        $syncArgs = @('--profile', 'tools', 'run', '--rm', 'cli', '--verbose', '--sync-jmdict',
                      '--xml', '/imports/JMdict.dtd', '--dic', '/imports/JMdict_e_NG',
                      '--furi', '/imports/JmdictFurigana.json')

        if ($DryRun) {
            Invoke-Compose ($syncArgs + @('--dry-run', '--output', '/app/uploads/jmdict-sync-changes.txt'))
            Write-Host "Dry run complete. Report: $(Join-Path $uploadsDir 'jmdict-sync-changes.txt')" -ForegroundColor Green
            Write-Host 'Dictionary files on disk were refreshed; the database was not touched.'
            break
        }

        Invoke-Compose $syncArgs
        # The sync activates and creates forms in the JMNedict range too, so the set built
        # from them is stale the moment it finishes.
        Update-WordSets
        # Sudachi tokenisation changes with the new dictionary, so cached parses are stale.
        Invoke-Compose @('--profile', 'tools', 'run', '--rm', 'cli', '--flush-redis')
        # The API reads system_full.dic once at startup.
        Invoke-Compose @('--profile', 'app', 'up', '-d')
        Write-Host 'Dictionaries updated: JMdict synced, Sudachi dictionary replaced, parser cache flushed.' -ForegroundColor Green
        Write-Host 'JMNedict was not synced: the CLI has no working command for it.' -ForegroundColor Yellow
    }
    'rebuild-wordsets' {
        Invoke-Compose @('up', '-d', 'postgres')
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
        if (-not (Test-Path -LiteralPath $bootstrapMarker)) {
            throw 'The database is not initialized. Run: .\scripts\local.ps1 bootstrap'
        }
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
