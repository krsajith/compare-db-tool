param(
    [Parameter(Mandatory = $true)][string]$BaselineCsv,
    [ValidateSet('postgres-dev', 'postgres-uat')][string]$TargetEnv = 'postgres-uat',
    [switch]$ValidateOnly
)
$ErrorActionPreference = 'Stop'
$baselineRows = @(Import-Csv -LiteralPath $BaselineCsv)
$tableNames = @('deals', 'clones', 'history', 'cancelled', 'active')
if ($baselineRows.Count -ne 5) { throw 'Use state.csv from a successful netting-02-capture-state run (five rows).' }
$first = $baselineRows[0]
$scopeColumns = @('tenant_id', 'business_unit', 'trade_a', 'trade_b', 'trade_c')
foreach ($column in $scopeColumns) {
    if ([string]::IsNullOrWhiteSpace($first.$column)) { throw "Baseline scope is missing $column." }
    foreach ($row in $baselineRows) {
        if ($row.$column -cne $first.$column) { throw "Baseline has inconsistent $column values." }
    }
}
if (@($first.trade_a, $first.trade_b, $first.trade_c) -match '^REPLACE-') { throw 'Replace fixture IDs before capturing a baseline.' }
$toolArguments = @('--rules', 'rules/netting-03-unchanged.xml', '--target-env', $TargetEnv, '--export', 'none',
    '--param', "tenant=$($first.tenant_id)", '--param', "bu=$($first.business_unit)",
    '--param', "tradeA=$($first.trade_a)", '--param', "tradeB=$($first.trade_b)", '--param', "tradeC=$($first.trade_c)")
foreach ($name in $tableNames) {
    $matchesForTable = @($baselineRows | Where-Object { $_.table_name -ceq $name })
    if ($matchesForTable.Count -ne 1) { throw "Baseline needs exactly one $name row." }
    $row = $matchesForTable[0]
    if ($row.row_count -notmatch '^\d+$' -or $row.state_hash -notmatch '^[0-9a-f]{32}$') {
        throw "Invalid count/hash for $name. Use the original state.csv without editing it."
    }
    $toolArguments += @('--param', "${name}Count=$($row.row_count)", '--param', "${name}Hash=$($row.state_hash)")
}
if ($ValidateOnly) { $toolArguments += '--validate' }
$launcher = Join-Path (Split-Path -Parent $PSScriptRoot) 'compare.ps1'
& $launcher @toolArguments
exit $LASTEXITCODE
