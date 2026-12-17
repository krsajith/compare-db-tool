# Six tables that might have been missed: legacy vs new, one rule per table family (tbl6-01 to tbl6-06). Read only.
#   .\tbl6-check.ps1                          dev (postgres-dev)
#   .\tbl6-check.ps1 -Envs postgres-uat       UAT (pass -Tenant when the UAT tenant id differs from the rule default)
#   .\tbl6-check.ps1 -EqDate 2026-10-02       compare date for the equity swap prices (tbl6-02)
#   .\tbl6-check.ps1 -DryRun                  print the commands only
# Quick rules first (profiles and presence), then the slow compare of tbl6-01 (fx_nc_factor_view over all CFS and RMC trades) as a deep rule.
# Send back the batch ZIP printed at the end.
param(
    [string[]]$Envs = @('postgres-dev'),
    [string]$Tenant = '',
    [string]$EqDate = '2026-10-02',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($Envs -match 'prod') { throw 'tbl6-check.ps1 is for dev and UAT. Refusing to run on a production datasource name.' }

$quick = @('rules\tbl6-02-equity-swaps-prices-legacy-vs-new.xml', 'rules\tbl6-03-monthly-reset-legacy-vs-new.xml', 'rules\tbl6-04-previous-vol-legacy-vs-new.xml',
          'rules\tbl6-05-timestamp-fx-exposure-legacy-vs-new.xml', 'rules\tbl6-06-commission-store-legacy-vs-new.xml')
$deep = @('rules\tbl6-01-fx-nc-factor-legacy-vs-new.xml')
$params = @("eqDate=$EqDate")
if ($Tenant -ne '') { $params += "tenant=$Tenant" }
$runArgs = @{ Rules = $quick; Envs = $Envs; Deep = $deep; Param = $params }
if ($DryRun) { $runArgs.DryRun = $true }

& "$PSScriptRoot\run-rules.ps1" @runArgs
