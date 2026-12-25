# OGP TZT multiplier (PR 409 recon, PR 410 netting and deal ticket): one command before the deploy, the same one after. Read only: it never refreshes or deploys.
#   1. DBeaver: sql\mig-recon-refresh-all.sql with fix := true, rebuild_tag := 'tzt-before'
#   2. .\tzt-check.ps1 -Phase before
#   3. merge and deploy PR 409
#   4. DBeaver: the same file with fix := true, rebuild_tag := 'tzt-after'
#   5. .\tzt-check.ps1 -Phase after
# Send back the ZIP printed at the end of steps 2 and 5.
#   -TargetEnv postgres-uat     another environment (default postgres-dev; production names are refused)
#   -LegacyDate 2026-12-18      after phase: also compare with legacy for this date (it must exist on both sides)
#   -Check                      only ask the databases whether every query is valid (no data is read)
#   -DryRun                     print the commands only
param(
    [Parameter(Mandatory = $true)][ValidateSet('before', 'after')][string]$Phase,
    [string]$TargetEnv = 'postgres-dev',
    [string]$LegacyDate,
    [switch]$Check,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
if ($TargetEnv -match 'prod') { throw 'tzt-check.ps1 is for dev and UAT. Refusing to run on a production datasource name.' }

$rules = @('rules\tzt-06-state.xml', 'rules\tzt-02-new-impact-ogp.xml', 'rules\tzt-04-netting-deal-ticket-ogp.xml')
if ($Phase -eq 'before') { $rules += 'rules\tzt-01-legacy-readers-ogp.xml' } else { $rules += 'rules\tzt-05-recon-before-after.xml' }
$params = @()
if ($LegacyDate) { $rules += 'rules\tzt-03-legacy-vs-new-ogp.xml'; $params += "valueDate=$LegacyDate" }

if ($Check) {
    $worst = 0
    foreach ($rule in $rules) {
        Write-Host "`n=== check $rule ==="
        & "$PSScriptRoot\compare.ps1" --rules $rule --target-env $TargetEnv --check
        $worst = [Math]::Max($worst, $LASTEXITCODE)
    }
    exit $worst
}
$runArgs = @{ Rules = $rules; Envs = @($TargetEnv) }
if ($params.Count) { $runArgs.Param = $params }
if ($DryRun) { $runArgs.DryRun = $true; & "$PSScriptRoot\run-rules.ps1" @runArgs; return }

$started = Get-Date
& "$PSScriptRoot\run-rules.ps1" @runArgs
$worst = $LASTEXITCODE
$zip = Get-ChildItem -File (Join-Path $PSScriptRoot 'out') -Filter 'batch-*.zip' | Where-Object { $_.LastWriteTime -ge $started } |
       Sort-Object LastWriteTime | Select-Object -Last 1
if (-not $zip) { throw 'No batch ZIP found under out\. Did the runs start?' }
$send = Join-Path $PSScriptRoot ("out\tzt-$Phase-$TargetEnv-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.zip')
Copy-Item -LiteralPath $zip.FullName -Destination $send
Write-Host ''
if ($Phase -eq 'before') {
    Write-Host 'Expected BEFORE the deploy: tzt-02 and tzt-04 show DIFFERENCES (TZT is still 744), tzt-06 PASS. tzt-06 must PASS before you deploy.'
} else {
    Write-Host 'Expected AFTER PR 409: tzt-02, tzt-05 and tzt-06 PASS. tzt-04 shows DIFFERENCES until PR 410 is deployed.'
}
Write-Host "SEND THIS FILE: $send"
exit $worst
