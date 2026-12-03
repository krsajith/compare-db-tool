# Settlement vols stall: the three checks in one go, one ZIP to send back. Read only.
#   .\settle-vols.ps1                       (UAT, CFS)
#   .\settle-vols.ps1 -Env postgres-dev
# 1 current-settings  settle-vols-01 as the server is configured
# 2 tuned-settings    settle-vols-01 with random_page_cost and work_mem changed for this session only
# 3 lateral-fix       settle-vols-02, timed run of the proposed query
# Every run uses lock_timeout 5s, so it gives up instead of queuing behind a waiting ALTER TABLE.
param(
    [string]$Env = 'postgres-uat',
    [string]$Bu = 'CFS'
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
$compare = Join-Path $PSScriptRoot 'compare.ps1'
$batch = Join-Path $PSScriptRoot ("out\settle-vols-$Env-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $batch | Out-Null

$runs = @(
    @{ Name = 'current-settings'; Rule = 'rules\settle-vols-01-live-check.xml'; Extra = @() },
    @{ Name = 'tuned-settings'; Rule = 'rules\settle-vols-01-live-check.xml'; Extra = @('--session', 'random_page_cost=1.25', '--session', 'work_mem=64MB') },
    @{ Name = 'lateral-fix'; Rule = 'rules\settle-vols-02-timed-plans.xml'; Extra = @() }
)

$results = foreach ($run in $runs) {
    Write-Host "`n=== $($run.Name) ==="
    $arguments = @('--rules', $run.Rule, '--target-env', $Env, '--param', "bu=$Bu", '--session', 'lock_timeout=5s',
        '--out', (Join-Path $batch $run.Name)) + $run.Extra
    & $compare @arguments
    [pscustomobject]@{ Run = $run.Name; Exit = $LASTEXITCODE }
}

$results | Format-Table -AutoSize | Out-String | Write-Host
$results | Export-Csv -NoTypeInformation -Path (Join-Path $batch 'BATCH.csv')
Compress-Archive -Path (Join-Path $batch '*') -DestinationPath "$batch.zip" -Force
Write-Host "Send back: $batch.zip"
exit [int](($results | Measure-Object -Property Exit -Maximum).Maximum)
