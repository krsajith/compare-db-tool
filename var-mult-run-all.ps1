# Runs the VaR multiplier rules (var-mult-03, 04, 05 and optionally 01, 02) on dev and UAT and collects the zips.
# All rules are read only. Usage from the tool folder:
#   .\var-mult-run-all.ps1                      dev and UAT, rules 03 04 05
#   .\var-mult-run-all.ps1 -Env postgres-dev    one environment only
#   .\var-mult-run-all.ps1 -IncludeLegacy       also var-mult-02 (stored legacy table vs new view, vd 2026-12-11)
#   .\var-mult-run-all.ps1 -Only 03          only the rule whose name contains 03 (any text works)
#   .\var-mult-run-all.ps1 -ValidateOnly        offline syntax check, no database connection
param(
    [string[]]$Env = @('postgres-dev', 'postgres-uat'),
    [string]$ValueDate = '2026-11-06',
    [string]$FromDate = '2026-11-01',
    [string[]]$Only = @(),
    [switch]$IncludeLegacy,
    [switch]$ValidateOnly
)

$ErrorActionPreference = 'Continue'
Set-Location -Path $PSScriptRoot
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$results = Join-Path $PSScriptRoot ("var-mult-results-" + $stamp)
New-Item -ItemType Directory -Force -Path $results | Out-Null

# rule file (without .xml), extra parameters
$rules = @(
    @{ Name = 'var-mult-05-view-change-regression'; Args = @('--param', "from_date=$FromDate") },
    @{ Name = 'var-mult-04-combined-var-config';    Args = @() },
    @{ Name = 'var-mult-03-statement-dependents';   Args = @('--param', "valueDate=$ValueDate", '--param', "from_date=$FromDate") }
)
if ($IncludeLegacy) {
    $rules += @{ Name = 'var-mult-02-stored-table-vs-new'; Args = @('--param', 'vd=2026-12-11', '--param', 'from_date=2026-12-01') }
}

if ($Only.Count -gt 0) { $rules = @($rules | Where-Object { $n = $_.Name; ($Only | Where-Object { $n -like ('*' + $_ + '*') }).Count -gt 0 }) }
$log = @()
foreach ($envName in $Env) {
    foreach ($rule in $rules) {
        $file = "rules\" + $rule.Name + ".xml"
        $started = Get-Date
        Write-Host ""
        Write-Host ("=== " + $envName + " : " + $rule.Name) -ForegroundColor Cyan
        $cmd = @('--rules', $file, '--target-env', $envName) + $rule.Args
        if ($ValidateOnly) { $cmd += '--validate' }
        & .\compare.ps1 @cmd
        $code = $LASTEXITCODE
        $copied = ''
        if (-not $ValidateOnly) {
            # the tool writes <rule>.zip into its result folder: pick the newest one written by this run
            $zip = Get-ChildItem -Path $PSScriptRoot -Recurse -Filter ($rule.Name + '*.zip') -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $started -and $_.FullName -notlike "$results*" } |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($zip) {
                $dest = Join-Path $results ($envName + '-' + $rule.Name + '.zip')
                Copy-Item -Path $zip.FullName -Destination $dest -Force
                $copied = $dest
            } else {
                $copied = 'zip not found under the tool folder, look in the result folder printed above'
            }
        }
        $log += [pscustomobject]@{ Env = $envName; Rule = $rule.Name; Exit = $code; Zip = $copied }
    }
}

Write-Host ""
Write-Host "=== Summary (exit 0 = all expectations met, other = see the console above and SUMMARY.md in the zip)" -ForegroundColor Green
$log | Format-Table -AutoSize -Wrap
$log | Export-Csv -Path (Join-Path $results 'run-summary.csv') -NoTypeInformation
Write-Host ("Results folder: " + $results)
if (-not $ValidateOnly) { Write-Host "Send the zips from that folder back." }
