# Checks for core PR 385 (underlying_settle_value_table.underlying_id collation): state and statistics, ownership, sort order, dropdown speed. Read only.
#   .\usv-collation.ps1                                                 dev and UAT
#   .\usv-collation.ps1 -Envs postgres-dev,postgres-uat,postgres-prod   all three (asks you to type the production name first)
#   .\usv-collation.ps1 -Envs postgres-prod                             production only
#   .\usv-collation.ps1 -DryRun                                         print the commands only
# Result DIFFERENCES = a check failed (see SUMMARY.md of that rule). Send back the one zip printed at the end.
param(
    [string[]]$Envs = @('postgres-dev', 'postgres-uat'),
    [string]$Cursor = 'CM C  Z29',
    [string]$Search = '%cm c%',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$rules = @(Get-ChildItem -Path 'rules\usv-collation-0[1-4]-*.xml' -File | Sort-Object Name)
if ($rules.Count -ne 4) { throw "Expected 4 usv-collation rules, found $($rules.Count). Run git pull." }

# Production needs its name typed, before anything starts.
if (-not $DryRun) {
    foreach ($envName in @($Envs | Where-Object { $_ -match 'prod' })) {
        $typed = Read-Host "PRODUCTION: 4 read-only rules will run on $envName. Type $envName to continue"
        if ($typed -cne $envName) { throw "Not confirmed. Nothing was run." }
    }
}

$batch = Join-Path $PSScriptRoot ('out\usv-collation-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$status = @{ 0 = 'PASS'; 1 = 'DIFFERENCES'; 2 = 'ERROR or PARTIAL' }
$results = @()
foreach ($envName in $Envs) {
    foreach ($rule in $rules) {
        $arguments = @('--rules', $rule.FullName, '--target-env', $envName, '--out', (Join-Path $batch "$envName\$($rule.BaseName)"))
        if ($rule.BaseName -like 'usv-collation-04-*') { $arguments += @('--param', "cursor=$Cursor", '--param', "search=$Search") }
        if ($envName -match 'prod') { $arguments += '--allow-prod' }
        if ($DryRun) { Write-Host ('.\compare.ps1 ' + ($arguments -join ' ')); continue }

        Write-Host "`n=== $envName  $($rule.BaseName) ==="
        & "$PSScriptRoot\compare.ps1" @arguments
        $code = $LASTEXITCODE
        $results += [pscustomobject]@{ Env = $envName; Rule = $rule.BaseName; Exit = $code; Result = $status[[int]$code] }
    }
}
if ($DryRun) { exit 0 }

New-Item -ItemType Directory -Force -Path $batch | Out-Null
$results | Format-Table -AutoSize | Out-String | Write-Host
$results | Export-Csv -NoTypeInformation -Path (Join-Path $batch 'BATCH.csv')
Compress-Archive -Path (Join-Path $batch '*') -DestinationPath "$batch.zip" -Force
Write-Host "Send back: $batch.zip"
exit [int](($results | Measure-Object -Property Exit -Maximum).Maximum)
