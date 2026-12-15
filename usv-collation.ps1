# Checks for core PR 385 (underlying_settle_value_table.underlying_id collation): state and statistics, ownership, sort order, dropdown speed. Read only.
#   .\usv-collation.ps1                        dev and UAT
#   .\usv-collation.ps1 -Envs postgres-uat     one environment
#   .\usv-collation.ps1 -DryRun                print the commands only
# Result DIFFERENCES = a check failed (see SUMMARY.md of that rule). Send back the batch zip printed at the end.
param(
    [string[]]$Envs = @('postgres-dev', 'postgres-uat'),
    [string]$Cursor = 'CM C  Z29',
    [string]$Search = '%cm c%',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($Envs -match 'prod') { throw 'usv-collation.ps1 is for dev and UAT. Run the rules one by one with compare.ps1 on production.' }

$runArgs = @{
    Rules = @('rules\usv-collation-0[1-4]-*.xml')
    Envs  = $Envs
    Param = @("cursor=$Cursor", "search=$Search")
}
if ($DryRun) { $runArgs.DryRun = $true }

& "$PSScriptRoot\run-rules.ps1" @runArgs
exit $LASTEXITCODE
