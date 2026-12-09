<#
 Runs every RBA/RBC recon parity rule and zips all result folders into ONE file you can send.
 Rules (all read only):
   legacy MySQL (once):  recon-rb-04-legacy-live-text-export, recon-rb-02-legacy-live-text-rba-rbc
   new Postgres (once per -Envs entry):  recon-rb-03-all-bu-fixed-fx-and-zero-columns, recon-rb-01-fixed-fx-and-zero-columns, recon-rb-05-null-and-fixed-detail, recon-rb-06-nc-factor-null-cause
   with -IncludeGap also the earlier zip-gap rules (target each env): recon-gap-01-zip-rule-impact, recon-gap-03-history-stores-and-dev-runs
   (recon-gap-02 reads legacy MySQL and is run once.)
 Steps: validate all rules offline first, then run each rule, then zip. A failing rule does not stop the others.
 Never passes --allow-prod, --apply or --restore. The tenant is the one written in the rules (override with -Tenant).
 Run from D:\taomish\compare-db-tool:
   .\recon-rb-run-all.ps1                                   (legacy + postgres-dev + postgres-uat)
   .\recon-rb-run-all.ps1 -Envs postgres-dev                (dev only)
   .\recon-rb-run-all.ps1 -Envs postgres-dev,postgres-uat -IncludeGap
   .\recon-rb-run-all.ps1 -Only rb-05                       (just the follow-up rule, both envs)
   .\recon-rb-run-all.ps1 -ListOnly                         (prints what it would run, runs nothing)
 Output: out\recon-rb-all-<yyyyMMdd-HHmmss>.zip  (each rule folder inside is named <env>__<rule folder>), plus RUN-SUMMARY.txt inside.
 Exit code: 0 all fine, 1 some rule reported differences, 2 some rule failed.
#>
param(
  [string[]]$Envs = @('postgres-dev','postgres-uat'),
  [string]$LegacyDb = 'mysql-oprdb02',
  [string]$Tenant = '',
  [switch]$IncludeGap,
  [switch]$SkipLegacy,
  [string[]]$Only = @(),   # run only rules whose name contains one of these words, e.g. -Only rb-05  or  -Only rb-04,rb-02
  [switch]$ListOnly
)
$ErrorActionPreference = 'Continue'
Set-Location -LiteralPath $PSScriptRoot

$legacyRules = @('recon-rb-04-legacy-live-text-export','recon-rb-02-legacy-live-text-rba-rbc')
$targetRules = @('recon-rb-03-all-bu-fixed-fx-and-zero-columns','recon-rb-01-fixed-fx-and-zero-columns','recon-rb-05-null-and-fixed-detail','recon-rb-06-nc-factor-null-cause','recon-rb-07-after-sync-check','recon-rb-08-price-inputs-by-value-date','recon-rb-10-who-changed-data','recon-rb-11-price-edits-and-coverage')
if ($IncludeGap) {
  $legacyRules += 'recon-gap-02-legacy-live-history-and-rules'
  $targetRules += @('recon-gap-01-zip-rule-impact','recon-gap-03-history-stores-and-dev-runs')
}

# plan: label, rule, extra args
$plan = @()
if (-not $SkipLegacy) { foreach ($r in $legacyRules) { $plan += [pscustomobject]@{ Label = 'legacy'; Rule = $r; Args = @() } } }
foreach ($e in $Envs) {
  foreach ($r in $targetRules) {
    $a = @('--target-env', $e)
    if ($Tenant) { $a += @('--param', "tenant=$Tenant") }
    $plan += [pscustomobject]@{ Label = $e; Rule = $r; Args = $a }
  }
}

if ($Only.Count -gt 0) { $plan = @($plan | Where-Object { $n = $_.Rule; ($Only | Where-Object { $n -like "*$_*" }).Count -gt 0 }) }
if ($plan.Count -eq 0) { Write-Host 'Nothing matches -Only' -ForegroundColor Red; exit 2 }
$missing = $plan | Where-Object { -not (Test-Path -LiteralPath "rules\$($_.Rule).xml") } | Select-Object -ExpandProperty Rule -Unique
if ($missing) { Write-Host "Rule file(s) not found in rules\: $($missing -join ', '). Run 'git pull' on branch stable." -ForegroundColor Red; exit 2 }

Write-Host "Plan ($($plan.Count) runs):" -ForegroundColor Cyan
$plan | ForEach-Object { Write-Host ("  {0,-14} {1}  {2}" -f $_.Label, $_.Rule, ($_.Args -join ' ')) }
if ($ListOnly) { exit 0 }

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$stage = Join-Path $PSScriptRoot "out\_stage-recon-rb-$stamp"
New-Item -ItemType Directory -Force -Path $stage | Out-Null
$outRoot = Join-Path $PSScriptRoot 'out'
$summary = New-Object System.Collections.Generic.List[string]
$summary.Add("recon-rb-run-all  started $stamp  envs: $($Envs -join ',')  legacy: $LegacyDb  gap rules: $IncludeGap")
$worst = 0

# 1. validate offline (no database access)
foreach ($p in ($plan | Sort-Object Rule, Label -Unique)) {
  $r = $p.Rule
  & .\compare.ps1 --rules "rules\$r.xml" --validate @($p.Args) | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Write-Host "validate FAILED for $r ($($p.Label), exit $LASTEXITCODE), nothing was run" -ForegroundColor Red
    Remove-Item -Recurse -Force $stage
    exit 2
  }
}
Write-Host "validate ok for all rules" -ForegroundColor Green

# 2. run
foreach ($p in $plan) {
  $before = @{}
  if (Test-Path $outRoot) { Get-ChildItem $outRoot -Directory | ForEach-Object { $before[$_.Name] = $true } }
  Write-Host "=== $($p.Label): $($p.Rule)" -ForegroundColor Cyan
  $sw = [Diagnostics.Stopwatch]::StartNew()
  & .\compare.ps1 --rules "rules\$($p.Rule).xml" @($p.Args)
  $code = $LASTEXITCODE
  $new = @()
  if (Test-Path $outRoot) {
    $new = Get-ChildItem $outRoot -Directory | Where-Object { -not $before.ContainsKey($_.Name) -and $_.Name -notlike '_stage-*' }
  }
  foreach ($d in $new) { Copy-Item -Recurse -Force -LiteralPath $d.FullName -Destination (Join-Path $stage ("{0}__{1}" -f $p.Label, $d.Name)) }
  $line = "{0,-14} {1,-52} exit {2}  {3:n0} s  folders: {4}" -f $p.Label, $p.Rule, $code, $sw.Elapsed.TotalSeconds, (($new | ForEach-Object Name) -join '; ')
  $summary.Add($line); Write-Host $line -ForegroundColor Yellow
  if ($code -gt $worst) { $worst = $code }
}

# 3. zip everything
$summary.Add("worst exit code: $worst (0 fine, 1 differences, 2 error)")
$summary | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $stage 'RUN-SUMMARY.txt')
$zip = Join-Path $outRoot "recon-rb-all-$stamp.zip"
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -Force
Remove-Item -Recurse -Force $stage
Write-Host ""
Write-Host "ZIP: $zip  ($([math]::Round((Get-Item $zip).Length/1MB,1)) MB)" -ForegroundColor Green
Write-Host "Send me that one zip."
exit $worst
