param(
    [ValidatePattern('^[a-z0-9][a-z0-9-]{0,49}$')]
    [string]$Slug = 'names',

    [ValidateLength(1, 100)]
    [string]$Name = 'Names',

    [string]$Description = 'All active entries imported from JMnedict.'
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$localDir = Join-Path $repoRoot '.local'
$envFile = Join-Path $localDir '.env'
$composeFile = Join-Path $repoRoot 'docker-compose.local.yml'

if (-not (Test-Path -LiteralPath $envFile)) {
    throw "Local configuration does not exist. Run: .\scripts\local.ps1 init"
}

Get-Content -LiteralPath $envFile | ForEach-Object {
    if ($_ -match '^([^#=]+)=(.*)$') {
        [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process')
    }
}

function ConvertTo-SqlLiteral([string]$Value) {
    return $Value.Replace("'", "''")
}

$slugSql = ConvertTo-SqlLiteral $Slug
$nameSql = ConvertTo-SqlLiteral $Name
$descriptionSql = ConvertTo-SqlLiteral $Description

$sql = @"
BEGIN;

INSERT INTO jiten."WordSets" ("Slug", "Name", "Description", "WordCount", "CreatedAt")
VALUES ('$slugSql', '$nameSql', '$descriptionSql', 0, CURRENT_TIMESTAMP)
ON CONFLICT ("Slug") DO NOTHING;

WITH target_set AS (
    SELECT "SetId"
    FROM jiten."WordSets"
    WHERE "Slug" = '$slugSql'
),
active_jmnedict_forms AS (
    SELECT
        wf."WordId",
        wf."ReadingIndex",
        (ROW_NUMBER() OVER (ORDER BY wf."WordId", wf."ReadingIndex") - 1)::integer AS "Position"
    FROM jmdict."WordForms" wf
    WHERE wf."WordId" >= 5000000
      AND wf."WordId" < 8000000
      AND wf."IsActiveInLatestSource" = TRUE
)
INSERT INTO jiten."WordSetMembers" ("SetId", "WordId", "ReadingIndex", "Position")
SELECT ts."SetId", f."WordId", f."ReadingIndex", f."Position"
FROM target_set ts
CROSS JOIN active_jmnedict_forms f
ON CONFLICT ("SetId", "WordId", "ReadingIndex") DO NOTHING;

UPDATE jiten."WordSets" ws
SET "WordCount" = (
    SELECT COUNT(DISTINCT wsm."WordId")
    FROM jiten."WordSetMembers" wsm
    WHERE wsm."SetId" = ws."SetId"
)
WHERE ws."Slug" = '$slugSql';

COMMIT;

SELECT
    ws."SetId",
    ws."Slug",
    ws."Name",
    ws."WordCount",
    COUNT(wsm.*) AS "FormCount"
FROM jiten."WordSets" ws
LEFT JOIN jiten."WordSetMembers" wsm ON wsm."SetId" = ws."SetId"
WHERE ws."Slug" = '$slugSql'
GROUP BY ws."SetId", ws."Slug", ws."Name", ws."WordCount";
"@

$sql | & docker compose `
    --project-name jiten-local `
    --env-file $envFile `
    -f $composeFile `
    exec -T postgres `
    psql -v ON_ERROR_STOP=1 -U $env:DB_USER -d $env:DB_NAME

if ($LASTEXITCODE -ne 0) {
    throw "Failed to create the local JMnedict word set (psql exit code $LASTEXITCODE)."
}

Write-Host "Local JMnedict word set '$Name' is ready."
