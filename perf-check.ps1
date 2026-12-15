# Why is dev / UAT slow: statistics, running statements, settings, indexes, plan of the settlement value view. Read only.
#   .\perf-check.ps1                                   dev and UAT
#   .\perf-check.ps1 -Envs postgres-uat -Bu CFS        one environment
#   .\perf-check.ps1 -DeadOnly                         only the dead-row check
#   .\perf-check.ps1 -Timed                            + really runs the settle view and the VaR / Traders Summary / FF Portfolio report queries (each stops after 120-180 s)
#   .\perf-check.ps1 -DryRun                           print the commands only
# Send back the batch zip printed at the end.
param(
    [string[]]$Envs = @('postgres-dev', 'postgres-uat'),
    [string]$Bu = 'CFS',
    [string]$FfBu = 'OGP',
    [string]$Tenant = '227cd5f5-4498-4dba-bda9-05b8edc41113',
    [string]$Schema = 'opera',
    [int]$SlowSeconds = 30,
    [switch]$Timed,
    [switch]$DeadOnly,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($Envs -match 'prod') { throw 'perf-check.ps1 is for dev and UAT. Refusing to run on a production datasource name.' }

# uatv-08 adds sequential scans, unused indexes and the top statements (those two need pg_stat_statements)
$rules = @('rules\perf-db-01-stats-and-activity.xml', 'rules\perf-db-02-settle-view-plan.xml', 'rules\uatv-08-passive-perf.xml', 'rules\perf-db-04-dead-rows.xml')
if ($DeadOnly) { $rules = @('rules\perf-db-04-dead-rows.xml') }
$runArgs = @{
    Rules = $rules
    Envs  = $Envs
    Param = @("schema=$Schema", "slowSeconds=$SlowSeconds", "tenant=$Tenant", "bu=$Bu", "ffBu=$FfBu")
}
if ($Timed) { $runArgs.Deep = @('rules\perf-db-03-settle-view-timed.xml', 'rules\perf-db-05-report-queries.xml') }
if ($DryRun) { $runArgs.DryRun = $true }

& "$PSScriptRoot\run-rules.ps1" @runArgs
