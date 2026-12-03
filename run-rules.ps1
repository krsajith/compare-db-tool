# Run several rule files, on one or more environments, and put all result ZIPs into one ZIP.
#   .\run-rules.ps1 -Rules rules\settle-vols-0[12]*.xml -Envs postgres-uat,postgres-dev -Param bu=CFS
# Default is one run at a time, in the order given. -Parallel starts them together (at most -MaxParallel),
# each with its own log file. Do not use -Parallel when one rule inspects sessions that another would create.
# A parameter is passed only to the rules that declare it. -DryRun prints the commands and runs nothing.
param(
    [Parameter(Mandatory = $true)][string[]]$Rules,
    [Parameter(Mandatory = $true)][string[]]$Envs,
    [string[]]$Param = @(),
    [switch]$Parallel,
    [int]$MaxParallel = 4,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
$compare = Join-Path $PSScriptRoot 'compare.ps1'
$batch = Join-Path $PSScriptRoot ("out\batch-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))

$files = @(foreach ($pattern in $Rules) {
    $found = @(Get-ChildItem -Path $pattern -File | Sort-Object Name)
    if ($found.Count -eq 0) { throw "No rule file matches: $pattern" }
    $found
})

$runs = @(foreach ($envName in $Envs) {
    foreach ($file in $files) {
        [xml]$xml = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
        $declared = @($xml.rules.parameters.param | ForEach-Object { $_.name })
        $arguments = @('--rules', $file.FullName, '--target-env', $envName, '--out', (Join-Path $batch "$envName\$($file.BaseName)"))
        foreach ($pair in $Param) {
            if ($declared -contains $pair.Split('=')[0]) { $arguments += @('--param', $pair) }
        }
        [pscustomobject]@{ Env = $envName; Rule = $file.BaseName; Arguments = $arguments; Exit = $null; Process = $null }
    }
})

if ($DryRun) {
    foreach ($run in $runs) { Write-Host (".\compare.ps1 " + ($run.Arguments -join ' ')) }
    return
}
New-Item -ItemType Directory -Force -Path $batch | Out-Null

if ($Parallel) {
    foreach ($run in $runs) {
        while (@($runs | Where-Object { $_.Process -and -not $_.Process.HasExited }).Count -ge $MaxParallel) { Start-Sleep -Seconds 1 }
        $log = Join-Path $batch "$($run.Env)-$($run.Rule)"
        $quoted = @($run.Arguments | ForEach-Object { '"' + $_ + '"' })
        $run.Process = Start-Process powershell.exe -PassThru -NoNewWindow `
            -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $compare + '"')) + $quoted) `
            -RedirectStandardOutput "$log.log" -RedirectStandardError "$log.err.log"
        $null = $run.Process.Handle   # keeps ExitCode readable after the process ends
        Write-Host "started $($run.Env) $($run.Rule)"
    }
    foreach ($run in $runs) { $run.Process.WaitForExit(); $run.Exit = $run.Process.ExitCode }
} else {
    foreach ($run in $runs) {
        Write-Host "`n=== $($run.Env)  $($run.Rule) ==="
        $arguments = $run.Arguments
        & $compare @arguments
        $run.Exit = $LASTEXITCODE
    }
}

$status = @{ 0 = 'PASS'; 1 = 'DIFFERENCES'; 2 = 'ERROR or PARTIAL' }
$table = $runs | Select-Object Env, Rule, Exit, @{ n = 'Result'; e = { $status[[int]$_.Exit] } }
$table | Format-Table -AutoSize | Out-String | Write-Host
$table | Export-Csv -NoTypeInformation -Path (Join-Path $batch 'BATCH.csv')

$zip = "$batch.zip"
Compress-Archive -Path (Join-Path $batch '*') -DestinationPath $zip
Write-Host "Send back: $zip"
exit [int](($runs | Measure-Object -Property Exit -Maximum).Maximum)
