# One command to verify the UAT migration: structure vs Liquibase, index health, planner stats, issue checks (+ exact counts with -Deep).
# Every finding that has a fix comes with the statement in FIX_UAT.sql; the verdict is UAT_VERIFY_SUMMARY.md. Read-only on UAT: nothing here changes data.
#   .\verify-uat.ps1                     quick checks (minutes)
#   .\verify-uat.ps1 -Deep               + exact row counts legacy MySQL vs UAT (slow: full count(*) on every table, legacy MySQL is frozen)
#   .\verify-uat.ps1 -OfflineGate        + view/function/trigger definition gate on the LOCAL restored copy (compare_schemas.py); the local copy must be a fresh restore of UAT
#   .\verify-uat.ps1 -DryRun             print the commands only
param(
    [string]$TargetEnv = 'postgres-uat',
    [switch]$Deep,
    [switch]$OfflineGate,
    [string]$LocalSchema = 'opera_uat',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($TargetEnv -match 'prod') { throw 'verify-uat.ps1 is for UAT. Refusing to run on a production datasource name.' }

$quick = @('rules\uatv-01-structure-vs-liquibase.xml', 'rules\uatv-02-columns-vs-liquibase.xml', 'rules\uatv-03-index-health.xml',
           'rules\uatv-04-stats-and-settings.xml', 'rules\uatv-06-latest-active-lot.xml')
$deepRules = @('rules\uatv-05-counts-legacy-vs-uat.xml')
$runArgs = @{ Rules = $quick; Envs = @($TargetEnv) }
if ($Deep) { $runArgs.Deep = $deepRules }
if ($DryRun) { $runArgs.DryRun = $true; & "$PSScriptRoot\run-rules.ps1" @runArgs; return }

$started = Get-Date
& "$PSScriptRoot\run-rules.ps1" @runArgs
$batch = Get-ChildItem -Directory (Join-Path $PSScriptRoot 'out') -Filter 'batch-*' | Where-Object { $_.CreationTime -ge $started.AddMinutes(-1) } |
         Sort-Object CreationTime | Select-Object -Last 1
if (-not $batch) { throw 'No batch folder found under out\. Did the runs start?' }
$envDir = Join-Path $batch.FullName $TargetEnv
$tmp = Join-Path $batch.FullName '_unzipped'

# CSV files of one rule (loose files and inside its zip)
function Get-RuleCsv([string]$dir) {
    $files = @(Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.csv' -File | Where-Object { $_.Name -notin @('TIMINGS.csv', 'PARAMETERS.csv') })
    if ($files.Count -gt 0) { return $files }          # loose files exist: the zip holds the same ones, do not read twice
    foreach ($z in @(Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.zip' -File)) {
        $to = Join-Path $tmp ($z.BaseName + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Expand-Archive -LiteralPath $z.FullName -DestinationPath $to -Force
        $files += @(Get-ChildItem -LiteralPath $to -Recurse -Filter '*.csv' -File | Where-Object { $_.Name -notin @('TIMINGS.csv', 'PARAMETERS.csv') })
    }
    $files
}

$summary = New-Object System.Collections.Generic.List[string]
$fix = New-Object System.Collections.Generic.List[string]
$rows = @()
$batchCsv = Import-Csv (Join-Path $batch.FullName 'BATCH.csv')
$fixCount = 0
foreach ($b in $batchCsv) {
    $dir = Join-Path $envDir $b.Rule
    $findings = @{}
    if (Test-Path $dir) {
        foreach ($f in (Get-RuleCsv $dir)) {
            $data = @(Import-Csv -LiteralPath $f.FullName)
            if ($data.Count -eq 0 -or -not ($data[0].PSObject.Properties.Name -contains 'fix_sql')) { continue }
            foreach ($r in $data) {
                $key = if ($r.PSObject.Properties.Name -contains 'problem') { $r.problem } else { $f.BaseName }
                $findings[$key] = 1 + [int]$findings[$key]
                if ($r.fix_sql) {
                    $fix.Add(('{0}|{1}|{2}' -f $key, $b.Rule, $r.fix_sql)); $fixCount++
                }
            }
        }
    }
    $detail = if ($findings.Count) { ($findings.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ', ' } else { '' }
    $rows += [pscustomobject]@{ Rule = $b.Rule; Result = $b.Result; Findings = $detail }
}

# counts verdict (only when -Deep ran)
$countsDir = Join-Path $envDir 'uatv-05-counts-legacy-vs-uat'
$countsLine = ''
if ($Deep -and (Test-Path $countsDir)) {
    $csvFolder = Join-Path $batch.FullName '_counts'
    New-Item -ItemType Directory -Force -Path $csvFolder | Out-Null
    foreach ($f in (Get-RuleCsv $countsDir)) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $csvFolder ([guid]::NewGuid().ToString('N').Substring(0, 6) + '-' + $f.Name)) }
    $verdict = Join-Path $batch.FullName 'count_verdict.csv'
    $out = & python (Join-Path $PSScriptRoot 'python-utils\uatv\uat_counts_verdict.py') $csvFolder --out $verdict
    $countsExit = $LASTEXITCODE
    $countsLine = ($out | Select-Object -First 1)
    $rows += [pscustomobject]@{ Rule = 'counts verdict (uat_counts_verdict.py)'; Result = $(if ($countsExit -eq 0) { 'PASS' } else { 'FAIL' }); Findings = $countsLine }
    foreach ($r in @(Import-Csv -LiteralPath $verdict | Where-Object { $_.fix_sql })) {
        $fix.Add(('counts_{0}|uatv-05|{1}  -- {2} {3}' -f $r.status, $r.fix_sql, $r.target_table, $r.bu)); $fixCount++
    }
}

# offline definition gate on the local restored copy
$gateLine = ''
if ($OfflineGate) {
    $script = 'D:\oga\analysis\liquibase-ref\compare_schemas.py'
    $gateOut = Join-Path $batch.FullName 'offline-gate'
    New-Item -ItemType Directory -Force -Path $gateOut | Out-Null
    & python $script --gate --targets $LocalSchema --out $gateOut | Tee-Object -FilePath (Join-Path $gateOut 'gate.txt') | Out-Null
    $rows += [pscustomobject]@{ Rule = "offline gate on local $LocalSchema (views/functions/triggers, G1-G8)"; Result = $(if ($LASTEXITCODE -eq 0) { 'PASS' } else { 'FAIL' }); Findings = "see $gateOut\GATE.md" }
}

# FIX_UAT.sql, grouped; indexes CONCURRENTLY must run outside a transaction block
$fixFile = Join-Path $batch.FullName 'FIX_UAT.sql'
$head = @(
    '-- FIX_UAT.sql: generated by verify-uat.ps1. REVIEW EVERY LINE, then run in a change window on UAT. Nothing was run for you.',
    '-- CREATE/DROP INDEX CONCURRENTLY cannot run inside a transaction: execute these one by one (DBeaver auto-commit mode).',
    '-- Duplicate-key fixes (ADD PRIMARY KEY / UNIQUE) can fail when duplicates exist: the comment above each says what to count first.',
    '-- Order: columns, constraints, indexes, triggers, ANALYZE.', '')
$ordered = $fix | Select-Object -Unique | Sort-Object { $p = $_.Split('|')[0]; if ($p -match 'column') { 1 } elseif ($p -match 'constraint|primary_key') { 2 } elseif ($p -match 'index') { 3 } elseif ($p -match 'trigger') { 4 } else { 5 } }, { $_ }
$body = foreach ($l in $ordered) { $p = $l.Split('|', 3); "-- [$($p[0])] $($p[1])`n$($p[2])" }
Set-Content -LiteralPath $fixFile -Value ($head + $body) -Encoding UTF8

$failed = @($rows | Where-Object { $_.Result -ne 'PASS' })
$md = @("# UAT migration verification", "", "Run: $(Get-Date -Format 'yyyy-MM-dd HH:mm') on datasource ``$TargetEnv`` (batch folder ``$($batch.FullName)``).",
        "Overall: **$(if ($failed.Count -eq 0) { 'PASS' } else { 'FAIL (' + $failed.Count + ' of ' + $rows.Count + ' checks)' })**.  Fix statements generated: $fixCount (see FIX_UAT.sql).", "",
        "| Check | Result | Findings |", "|---|---|---|")
foreach ($r in $rows) { $md += "| $($r.Rule) | $($r.Result) | $($r.Findings) |" }
$md += @("", "Result legend: PASS, DIFFERENCES = a check found something (FAIL), ERROR or PARTIAL = the rule did not finish (read its log).",
         "Not covered here (needs the other chat): hot-query timings per screen, see analysis\uat-verify\HANDOFF_hot-query-probes.md.")
if (-not $Deep) { $md += "Row counts legacy vs UAT were NOT run (use -Deep)." }
$mdFile = Join-Path $batch.FullName 'UAT_VERIFY_SUMMARY.md'
Set-Content -LiteralPath $mdFile -Value $md -Encoding UTF8
Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $batch.FullName '*') -DestinationPath "$($batch.FullName)-verify.zip" -Force
Get-Content -LiteralPath $mdFile | Write-Host
Write-Host "`nSummary : $mdFile`nFixes   : $fixFile`nSend back: $($batch.FullName)-verify.zip"
exit $(if ($failed.Count -eq 0) { 0 } else { 1 })
