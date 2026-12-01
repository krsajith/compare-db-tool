<#
 Backdate validation runner (CFS): opera (new) against the loaded legacy copy, inside one PostgreSQL database.
 Steps per rule: validate (offline), check (asks the database to prepare and EXPLAIN, reads nothing), run with export none.
 Memory and timeouts are passed as PostgreSQL session settings (global for the run), per query timeouts are in the rules.
 Example:  .\backdate-validate.ps1 -Env postgres-dev -ValueDate 2026-11-06 -Mode small
 Modes: inventory | small | medium | heavy | drill | recon | direct | all      (run small first, heavy last and in a quiet window)
 Never passes allow-prod or apply. Exit code of the last failing step is returned.
#>
param(
  [Parameter(Mandatory=$true)][string]$Env,
  [string]$ValueDate = '2026-11-06',
  [string]$Tenant = '227cd5f5-4498-4dba-bda9-05b8edc41113',
  [string]$Bu = 'CFS',
  [ValidateSet('inventory','small','medium','heavy','drill','recon','reconpairs','direct','all')][string]$Mode = 'small',
  [string]$WorkMem = '512MB',            # per sort or hash step; raise to 1GB if SUMMARY shows temp files or slow sorts
  [string]$MaintenanceWorkMem = '2GB',   # index builds and ANALYZE (the prep script); harmless for the read only rules
  [switch]$SkipCheck
)
$ErrorActionPreference = 'Stop'
$session = @(
  '--session', "work_mem=$WorkMem", '--session', "maintenance_work_mem=$MaintenanceWorkMem",
  '--session', 'hash_mem_multiplier=2', '--session', 'max_parallel_workers_per_gather=4',
  '--session', 'statement_timeout=0', '--session', 'lock_timeout=30s', '--session', 'idle_in_transaction_session_timeout=0'
)
$common = @('--target-env', $Env, '--param', "tenant=$Tenant", '--param', "bu=$Bu", '--param', "valueDate=$ValueDate")
$rules = switch ($Mode) {
  'inventory' { @('backdate-09-loaded-inventory') }
  'small'     { @('backdate-10-validate-small-cfs') }
  'medium'    { @('backdate-11-validate-medium-cfs') }
  'heavy'     { @('backdate-12-validate-heavy-cfs') }
  'drill'     { @('backdate-20-drill-diffs-cfs') }
  'recon'     { @('backdate-31-recon-settle-column-counts-cfs','backdate-32-recon-settle-why-cfs') }
  'reconpairs' { @('backdate-30-recon-settle-by-trade-cfs') }
  'direct'    { @('backdate-40-direct-legacy-cfs') }
  'all'       { @('backdate-10-validate-small-cfs','backdate-11-validate-medium-cfs','backdate-12-validate-heavy-cfs') }
}
$worst = 0
foreach ($r in $rules) {
  $file = "rules\$r.xml"
  Write-Host "=== $r  (env $Env, valueDate $ValueDate, work_mem $WorkMem)" -ForegroundColor Cyan
  & .\compare.ps1 --rules $file --validate @common
  if ($LASTEXITCODE -ne 0) { Write-Host "validate failed, stopping" -ForegroundColor Red; exit $LASTEXITCODE }
  if (-not $SkipCheck) {
    & .\compare.ps1 --rules $file --check @common @session
    if ($LASTEXITCODE -ne 0) { Write-Host "check failed (missing table or column?), read CHECK.md in the out folder" -ForegroundColor Red; exit $LASTEXITCODE }
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $exp = if ($Mode -in 'recon','reconpairs','drill','direct') { 'sample' } else { 'none' }
  & .\compare.ps1 --rules $file --export $exp @common @session
  $code = $LASTEXITCODE
  Write-Host ("=== {0} finished in {1:n0} s, exit code {2} (0 all expectations met, 1 differences, 2 error)" -f $r, $sw.Elapsed.TotalSeconds, $code) -ForegroundColor Yellow
  if ($code -gt $worst) { $worst = $code }
}
Write-Host "Send me SUMMARY.md and FINDINGS.md of each out folder (and the zip if you want samples)."
exit $worst
