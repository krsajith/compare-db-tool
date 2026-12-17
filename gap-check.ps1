# Who reads the legacy tables that the migration sheet marks "Not used"? Read only, legacy MySQL plus PG presence.
#   .\gap-check.ps1                              dev (postgres-dev)
#   .\gap-check.ps1 -Envs postgres-uat           UAT
#   .\gap-check.ps1 -FocusOnly                   only extract_mult_factor_table (fast, run this first)
#   .\gap-check.ps1 -DryRun                      print the commands only
# Quick rules run first and the ZIP is written; the three heavy reader searches (about 15,000 view definitions)
# run after that and the ZIP is written again. Send back the batch ZIP printed at the end.
param(
    [string[]]$Envs = @('postgres-dev'),
    [switch]$FocusOnly,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($Envs -match 'prod') { throw 'gap-check.ps1 is for dev and UAT. Refusing to run on a production datasource name.' }

$quick = @('rules\gap-11-extract-mult-factor.xml')
$deep = @()
if (-not $FocusOnly) {
    $quick += @('rules\gap-10-04-legacy-table-state.xml', 'rules\gap-10-05-pg-presence.xml')
    $deep = @('rules\gap-10-01-readers-views.xml', 'rules\gap-10-02-readers-routines.xml', 'rules\gap-10-03-readers-triggers-events.xml')
}
$runArgs = @{ Rules = $quick; Envs = $Envs }
if ($deep.Count -gt 0) { $runArgs.Deep = $deep }
if ($DryRun) { $runArgs.DryRun = $true }

& "$PSScriptRoot\run-rules.ps1" @runArgs
