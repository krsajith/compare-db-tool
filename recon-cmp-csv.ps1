<#
 Trade-level compare of the settle Recon with a legacy CSV, all on this machine (10 Dec 2026).
 Use when the legacy MySQL is not reachable from the tool: export the legacy side in DBeaver (Q5 of
 D:\oga\analysis\recon-cfs-parity-2026-12-10\legacy-cfs-recon-summary-dbeaver.sql, Execute > Export From Query > CSV).

 Steps:
   1. runs rule recon-cmp-02-cfs-trade-level on the target (unless -NewCsv is given), which writes trades.csv (about 1.2 M rows) under out\
   2. runs python-utils\compare_recon_trades.py LEGACY vs NEW
   3. zips only the result (SUMMARY.txt, diffs.csv, only_legacy.csv, only_new.csv) to out\recon-cmp-csv-<stamp>.zip

 Examples (run from D:\taomish\compare-db-tool after git pull on branch stable):
   .\recon-cmp-csv.ps1 -LegacyCsv C:\Users\Unnathy\Downloads\legacy_q5_trades.csv
   .\recon-cmp-csv.ps1 -LegacyCsv C:\Users\Unnathy\Downloads\legacy_q5_trades.csv -Env postgres-uat
   .\recon-cmp-csv.ps1 -LegacyCsv ...\legacy_q5_trades.csv -NewCsv out\<folder>\trades.csv     (reuse an earlier dev export)
#>
param(
  [Parameter(Mandatory = $true)][string]$LegacyCsv,
  [string]$Env = 'postgres-dev',
  [string]$Bu = 'CFS',
  [string]$NewCsv = '',
  [string]$Tol = '0.01'
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if (-not (Test-Path -LiteralPath $LegacyCsv)) { Write-Host "Legacy CSV not found: $LegacyCsv" -ForegroundColor Red; exit 2 }
$outRoot = Join-Path $PSScriptRoot 'out'
New-Item -ItemType Directory -Force -Path $outRoot | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

if (-not $NewCsv) {
  $before = @{}
  Get-ChildItem $outRoot -Directory | ForEach-Object { $before[$_.Name] = $true }
  Write-Host "=== $Env : recon-cmp-02-cfs-trade-level (exports every row of the published $Bu settle Recon)" -ForegroundColor Cyan
  & .\compare.ps1 --rules rules\recon-cmp-02-cfs-trade-level.xml --target-env $Env --param "bu=$Bu"
  if ($LASTEXITCODE -ne 0) { Write-Host "rule failed (exit $LASTEXITCODE)" -ForegroundColor Red; exit 2 }
  $new = Get-ChildItem $outRoot -Directory | Where-Object { -not $before.ContainsKey($_.Name) -and $_.Name -like '*recon-cmp-02*' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $new) { Write-Host 'output folder of recon-cmp-02 not found under out\' -ForegroundColor Red; exit 2 }
  $found = Get-ChildItem -LiteralPath $new.FullName -Recurse -Filter 'trades.csv' | Select-Object -First 1
  if (-not $found) { Write-Host "trades.csv not found in $($new.FullName)" -ForegroundColor Red; exit 2 }
  $NewCsv = $found.FullName
}
if (-not (Test-Path -LiteralPath $NewCsv)) { Write-Host "New CSV not found: $NewCsv" -ForegroundColor Red; exit 2 }

$res = Join-Path $outRoot "_recon-cmp-csv-$stamp"
Write-Host "=== compare: $LegacyCsv  vs  $NewCsv" -ForegroundColor Cyan
& python -I (Join-Path $PSScriptRoot 'python-utils\compare_recon_trades.py') $LegacyCsv $NewCsv $res --tol $Tol
if ($LASTEXITCODE -ne 0) { Write-Host "compare failed (exit $LASTEXITCODE)" -ForegroundColor Red; exit 2 }
"env $Env  bu $Bu`nlegacy $LegacyCsv`nnew $NewCsv" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $res 'INPUTS.txt')
$zip = Join-Path $outRoot "recon-cmp-csv-$stamp.zip"
Compress-Archive -Path (Join-Path $res '*') -DestinationPath $zip -Force
Remove-Item -Recurse -Force $res
Write-Host ""
Write-Host "ZIP: $zip  ($([math]::Round((Get-Item $zip).Length/1MB,1)) MB)" -ForegroundColor Green
Write-Host 'Send me that one zip.'
exit 0
