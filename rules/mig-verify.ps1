# One run per environment -> one zip. Read-only. See rules\mig-verify-commands.md
param(
    [Parameter(Mandatory)][ValidateSet('postgres-dev','postgres-uat')][string]$TargetEnv,
    [string]$Tenant = '227cd5f5-4498-4dba-bda9-05b8edc41113',
    [switch]$WithLegacy,  # adds the legacy MySQL object-gap rules (needs mysql-oprdb02 access, slower)
    [string]$FromZip,     # rerun only the rules that were not PASS in an earlier mig-verify zip
    [string[]]$Only       # or name the rules to run, e.g. -Only mig-verify-04-spot-case,mig-recon-01-check
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$name = "mig-verify-$TargetEnv-$stamp" + $(if ($FromZip -or $Only) {"-rerun"} else {""})
$runDir = Join-Path $root "out\$name"
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

# rule file (no .xml), takes tenant param?
$steps = @(
    @{ r='target-identity';                        t=$false; q='Which database is this (server, counts)' },
    @{ r='mig-verify-01-checks';                   t=$true;  q='23 known migration issues, PASS/FAIL per issue (I04 I07 I09 ... I36)' },
    @{ r='mig-verify-02-detail';                   t=$true;  q='Detail rows behind BU, status, spot case, spellings' },
    @{ r='mig-lal-01-check';                       t=$false; q='latest_active_lot = rule per BU (missing/extra/different) + triggers' },
    @{ r='mig-recon-01-check';                     t=$true;  q='Recon snapshots stale against the cache' },
    @{ r='recon-snapshot-columns-01-status-all-bus'; t=$true; q='Recon snapshot columns, builders, refresh status per BU' },
    @{ r='mig-verify-03-typefix';                  t=$true;  q='Lots/price columns are double, not numeric(18,4)' },
    @{ r='mig-verify-04-spot-case';                t=$false; q='Spot id letter case in mapping tables' },
    @{ r='mig-verify-05-applied-status';           t=$false; q='Valuation dates, trade-id counters, masters (md5), config (XOGA-747/750)' }
)
if ($WithLegacy) {
    $steps += @{ r='legacy-vs-pg-objects';     t=$false; q='Legacy objects with no PG counterpart, empty PG tables' }
    $steps += @{ r='legacy-views-vs-pg-tables'; t=$false; q='Legacy views that became PG tables' }
}

if ($FromZip) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [IO.Compression.ZipFile]::OpenRead($FromZip)
    try {
        $e = $z.Entries | Where-Object { $_.Name -eq 'MIGRATION_VERIFY_SUMMARY.md' } | Select-Object -First 1
        if (-not $e) { throw "No MIGRATION_VERIFY_SUMMARY.md in $FromZip" }
        $rd = New-Object IO.StreamReader($e.Open()); $text = $rd.ReadToEnd(); $rd.Close()
    } finally { $z.Dispose() }
    $Only = @(); foreach ($line in ($text -split "`n")) {
        if ($line -match '^\|\s*([^|\s]+)\s*\|\s*(\d+)\s*\|' -and [int]$Matches[2] -ne 0) { $Only += $Matches[1] } }
    Write-Host "Rules not PASS in the earlier run: $($Only -join ', ')"
    if ($Only.Count -eq 0) { Write-Host 'Nothing to rerun.'; return }
}
if ($Only) { $steps = @($steps | Where-Object { $Only -contains $_.r }) }
$rows = @()
foreach ($s in $steps) {
    $rule = $s.r
    Write-Host "=== $rule ($TargetEnv) ===" -ForegroundColor Cyan
    $out = Join-Path $runDir $rule
    $a = @('--rules', "rules\$rule.xml", '--target-env', $TargetEnv, '--out', $out)
    if ($s.t) { $a += @('--param', "tenant=$Tenant") }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & (Join-Path $root 'compare.ps1') @a | Tee-Object -FilePath (Join-Path $runDir "$rule.console.txt") | Out-Host
    $code = $LASTEXITCODE
    $sw.Stop()
    $verdict = switch ($code) { 0 {'PASS'} 1 {'FAIL (difference or expectation not met)'} default {'ERROR (query failed or partial: not proof)'} }
    $rows += [pscustomobject]@{ Rule=$rule; Exit=$code; Verdict=$verdict; Seconds=[int]$sw.Elapsed.TotalSeconds; Question=$s.q }
}

$md = @("# Migration verification, $TargetEnv, $stamp", '', "Tenant: $Tenant", '',
        '| Rule | Exit | Verdict | Sec | Question |', '|---|---|---|---|---|')
foreach ($r in $rows) { $md += "| $($r.Rule) | $($r.Exit) | $($r.Verdict) | $($r.Seconds) | $($r.Question) |" }
$md += @('', 'Exit 0 = PASS, 1 = a check failed, 2 = error (a failed or partial query proves nothing).',
         'Details per rule: folder with the rule name (SUMMARY.md, CSVs) and the .console.txt next to it.')
$md | Set-Content -Encoding utf8 (Join-Path $runDir 'MIGRATION_VERIFY_SUMMARY.md')

$zip = Join-Path $root "out\$name.zip"
# nested per-rule zips are not needed in the combined zip
Get-ChildItem -LiteralPath $runDir -Recurse -File -Filter *.zip | Remove-Item -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $runDir '*') -DestinationPath $zip -Force
Write-Host ''
$rows | Format-Table Rule,Exit,Verdict,Seconds -AutoSize | Out-Host
Write-Host "SEND THIS ZIP: $zip" -ForegroundColor Green
