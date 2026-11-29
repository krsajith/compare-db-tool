param(
    [ValidateSet('postgres-dev','postgres-uat')][string]$TargetEnv = 'postgres-uat',
    [string]$Tenant = '227cd5f5-4498-4dba-bda9-05b8edc41113',
    [string]$BU = 'CFS'
)
$script:NettingRoot = Split-Path -Parent $PSScriptRoot
$script:NettingEnvironment = $TargetEnv
$script:NettingTenant = $Tenant
$script:NettingBU = $BU
$script:NettingPairs = @()
$script:NettingPair = $null

function Read-NettingCsv([string]$Path) {
    Import-Csv -LiteralPath $Path | ForEach-Object {
        foreach ($property in $_.PSObject.Properties) {
            if ($property.Value -ceq '\N') { $property.Value = $null }
        }
        $_
    }
}

function Convert-NettingNumber([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { throw 'A required baseline quantity/version is NULL. Choose a clean fixture.' }
    return [decimal]::Parse($Value, [System.Globalization.NumberStyles]::Number, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Invoke-NettingRule([string]$Rule, [string[]]$Parameters = @()) {
    $resultBase = Join-Path $script:NettingRoot ('out/netting-session/' + [guid]::NewGuid().ToString('N'))
    $toolArguments = @('--rules', "rules/$Rule.xml", '--target-env', $script:NettingEnvironment,
        '--export', 'none', '--out', $resultBase, '--param', "tenant=$script:NettingTenant", '--param', "bu=$script:NettingBU") + $Parameters
    & (Join-Path $script:NettingRoot 'compare.ps1') @toolArguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Rule ended with exit $LASTEXITCODE. Review $resultBase before continuing." }
    return $resultBase
}

function Find-NettingPairs([string]$Security = '') {
    $resultBase = Invoke-NettingRule 'netting-00-pairs' @('--param', "security=$Security")
    $csv = @(Get-ChildItem -LiteralPath $resultBase -Recurse -File -Filter pairs.csv)
    if ($csv.Count -ne 1) { throw 'Expected exactly one pairs.csv in this run.' }
    $script:NettingPairs = @(Read-NettingCsv $csv[0].FullName)
    $index = 0
    $script:NettingPairs | ForEach-Object {
        $index++
        [pscustomobject]@{ Index=$index; SecurityID=$_.security_id; Counterparty=$_.counterparty;
            Subportfolio=$_.subportfolio; BuyTrade=$_.buy_trade; BuyLots=$_.buy_lots;
            SellTrade=$_.sell_trade; SellLots=$_.sell_lots; SecondSell=$_.sell2_trade; SecondBuy=$_.buy2_trade }
    } | Format-Table -AutoSize -Wrap | Out-Host
    Write-Host "Complete pair details: $($csv[0].FullName)"
}

function Select-NettingPair([int]$Index = 1) {
    if ($Index -lt 1 -or $Index -gt $script:NettingPairs.Count) { throw 'Run Find-NettingPairs, then choose one displayed Index.' }
    $script:NettingPair = $script:NettingPairs[$Index - 1]
    $script:NettingPair | Format-List | Out-Host
    return $script:NettingPair
}

function Get-NettingRows {
    param([ValidateSet('Partial','Full','TooMuch','Duplicate','SharedBuyOver','SharedSellOver','SharedBuyValid','Decimal')][string]$Case = 'Partial')
    $p = $script:NettingPair
    if ($null -eq $p) { throw 'Select a pair first.' }
    $b = [Math]::Abs((Convert-NettingNumber $p.buy_lots))
    $s = [Math]::Abs((Convert-NettingNumber $p.sell_lots))
    $capacity = [Math]::Min($b,$s)
    $q = [Math]::Floor($capacity * [decimal]0.4 * 1000000) / 1000000
    $rows = @()
    if ($Case -in @('SharedBuyOver','SharedBuyValid','Decimal')) {
        if ([string]::IsNullOrWhiteSpace($p.sell2_trade)) { throw 'Choose a pair with SecondSell populated.' }
        $s2 = [Math]::Abs((Convert-NettingNumber $p.sell2_lots))
        if ($Case -eq 'SharedBuyOver') {
            $q = [Math]::Floor($b * [decimal]0.6 * 1000000) / 1000000
            $q2 = $q
            if (2*$q -le $b) { throw 'Lots are too small for a six-place over-allocation fixture.' }
        } elseif ($Case -eq 'SharedBuyValid') {
            $q = [Math]::Floor($b * [decimal]0.4 * 1000000) / 1000000
            $q2 = $b-$q
        } else {
            $q = [decimal]0.333333; $q2 = [decimal]0.666667
            if ($b -lt 1) { throw 'Decimal example needs at least one BUY lot.' }
        }
        if ($s -lt $q -or $s2 -lt $q2) { throw 'SELL availability is insufficient to isolate the shared-BUY test. Choose another pair.' }
        $rows += [pscustomobject]@{derivative_type=$p.derivative_type;contract_month=$p.contract_month;buy_contract_number=$p.buy_contract;buy_price=$p.buy_price;sell_contract_number=$p.sell_contract;sell_price=$p.sell_price;lots=$q}
        $rows += [pscustomobject]@{derivative_type=$p.derivative_type;contract_month=$p.contract_month;buy_contract_number=$p.buy_contract;buy_price=$p.buy_price;sell_contract_number=$p.sell2_contract;sell_price=$p.sell2_price;lots=$q2}
    } elseif ($Case -eq 'SharedSellOver') {
        if ([string]::IsNullOrWhiteSpace($p.buy2_trade)) { throw 'Choose a pair with SecondBuy populated.' }
        $q = [Math]::Floor($s * [decimal]0.6 * 1000000) / 1000000
        if (2*$q -le $s -or $b -lt $q -or [Math]::Abs((Convert-NettingNumber $p.buy2_lots)) -lt $q) {
            throw 'Choose a pair with sufficient BUY legs to isolate shared-SELL over-allocation.'
        }
        $rows += [pscustomobject]@{derivative_type=$p.derivative_type;contract_month=$p.contract_month;buy_contract_number=$p.buy_contract;buy_price=$p.buy_price;sell_contract_number=$p.sell_contract;sell_price=$p.sell_price;lots=$q}
        $rows += [pscustomobject]@{derivative_type=$p.derivative_type;contract_month=$p.contract_month;buy_contract_number=$p.buy2_contract;buy_price=$p.buy2_price;sell_contract_number=$p.sell_contract;sell_price=$p.sell_price;lots=$q}
    } else {
        if ($Case -in @('Full','Duplicate')) { $q = $capacity }
        if ($Case -eq 'TooMuch') { $q = [Math]::Max($b,$s)+1 }
        $rows += [pscustomobject]@{derivative_type=$p.derivative_type;contract_month=$p.contract_month;buy_contract_number=$p.buy_contract;buy_price=$p.buy_price;sell_contract_number=$p.sell_contract;sell_price=$p.sell_price;lots=$q}
        if ($Case -eq 'Duplicate') { $rows += $rows[0] }
    }
    if (@($rows | Where-Object { $_.lots -le 0 }).Count) { throw 'Generated quantity is zero. Choose larger fixtures.' }
    return $rows
}

function Save-NettingState([string[]]$Trades) {
    if ($null -eq $script:NettingPair) { throw 'Select a pair first.' }
    if (-not $Trades) { $Trades = @($script:NettingPair.buy_trade,$script:NettingPair.sell_trade) }
    if ($Trades.Count -lt 1 -or $Trades.Count -gt 3) { throw 'Supply one to three original Trade IDs.' }
    while ($Trades.Count -lt 3) { $Trades += $Trades[-1] }
    $parameters = @('--param', "tradeA=$($Trades[0])", '--param', "tradeB=$($Trades[1])", '--param', "tradeC=$($Trades[2])")
    $resultBase = Invoke-NettingRule 'netting-02-capture-state' $parameters
    $state = @(Get-ChildItem -LiteralPath $resultBase -Recurse -File -Filter state.csv)
    $fixtures = @(Get-ChildItem -LiteralPath $resultBase -Recurse -File -Filter fixtures.csv)
    if ($state.Count -ne 1 -or $fixtures.Count -ne 1) { throw 'Capture did not produce exactly one state.csv and fixtures.csv.' }
    $capture = [pscustomobject]@{StateCsv=$state[0].FullName;FixturesCsv=$fixtures[0].FullName;
        Tenant=$script:NettingTenant;BU=$script:NettingBU;Environment=$script:NettingEnvironment;
        ValueDate=$script:NettingPair.value_date;SettlementDate=$script:NettingPair.settlement_date}
    $capture | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $resultBase 'session-capture.json') -Encoding UTF8
    Read-NettingCsv $capture.FixturesCsv | Format-Table trade_id,original_lots,lots_to_be_netted,netted_lots,version_no,netting_id,contract_lookup_rows -AutoSize -Wrap | Out-Host
    Write-Host "Baseline: $($capture.StateCsv)"
    return $capture
}

function Assert-NettingCapture($Capture) {
    if ($Capture.Tenant -cne $script:NettingTenant -or $Capture.BU -cne $script:NettingBU -or $Capture.Environment -cne $script:NettingEnvironment) {
        throw 'Capture scope/environment does not match this session.'
    }
}

function Get-NettingFixture($Capture,[string]$Trade) {
    Assert-NettingCapture $Capture
    $matchesForTrade = @(Read-NettingCsv $Capture.FixturesCsv | Where-Object { $_.trade_id -ceq $Trade })
    if ($matchesForTrade.Count -ne 1) { throw 'Capture needs exactly one fixture row for the requested Trade ID.' }
    return $matchesForTrade[0]
}

function Get-NettingCapacity($Before) {
    $buy = Get-NettingFixture $Before $script:NettingPair.buy_trade
    $sell = Get-NettingFixture $Before $script:NettingPair.sell_trade
    return [Math]::Min([Math]::Abs((Convert-NettingNumber $buy.lots_to_be_netted)),
        [Math]::Abs((Convert-NettingNumber $sell.lots_to_be_netted)))
}

function Test-NettingUnchanged($Before) {
    Assert-NettingCapture $Before
    & (Join-Path $script:NettingRoot 'rules/netting-verify-unchanged.ps1') -BaselineCsv $Before.StateCsv -TargetEnv $script:NettingEnvironment | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Unchanged check failed: exit $LASTEXITCODE. Read the printed results." }
}

function Test-NettingEvent {
    param($Before,[string]$NettingId,[string]$Trade,[decimal]$Lots,[decimal]$BatchLots,[int]$ExpectedTrades=2)
    $f = Get-NettingFixture $Before $Trade
    if ([string]::IsNullOrWhiteSpace($NettingId)) { throw 'Supply the actual successful Netting ID.' }
    $parameters = @('--param',"trade=$Trade",'--param',"nettingId=$NettingId",'--param',"beforeSigned=$($f.lots_to_be_netted)",
        '--param',"cumulativeBefore=$($f.netted_lots)",'--param',"beforeVersion=$($f.version_no)",
        '--param',"eventLots=$($Lots.ToString([System.Globalization.CultureInfo]::InvariantCulture))",
        '--param',"batchLots=$($BatchLots.ToString([System.Globalization.CultureInfo]::InvariantCulture))",
        '--param',"expectedTrades=$ExpectedTrades",'--param',"valueDate=$($Before.ValueDate)",'--param',"settlementDate=$($Before.SettlementDate)")
    Invoke-NettingRule 'netting-04-event' $parameters | Out-Host
}

function Test-NettingCancel {
    param($BeforeEvent,$BeforeCancel,[string]$CancelledId,[string]$Trade,[decimal]$Lots,[int]$ExpectedTrades=2)
    $e = Get-NettingFixture $BeforeEvent $Trade
    $c = Get-NettingFixture $BeforeCancel $Trade
    if ([string]::IsNullOrWhiteSpace($CancelledId)) { throw 'Supply the actual cancelled Netting ID.' }
    $priorDate = if ([string]::IsNullOrWhiteSpace($e.netting_date)) { '2000-01-01' } else { $e.netting_date }
    $parameters = @('--param',"trade=$Trade",'--param',"cancelledId=$CancelledId",'--param',"originalSigned=$($e.original_lots)",
        '--param',"restoredSigned=$($e.lots_to_be_netted)",'--param',"beforeCancelVersion=$($c.version_no)",
        '--param',"eventLots=$($Lots.ToString([System.Globalization.CultureInfo]::InvariantCulture))",'--param',"expectedTrades=$ExpectedTrades",
        '--param',"valueDate=$($BeforeEvent.ValueDate)",'--param',"expectedPriorId=$($e.netting_id)",'--param',"expectedPriorDate=$priorDate")
    Invoke-NettingRule 'netting-05-cancel' $parameters | Out-Host
}

Write-Host 'Netting commands loaded. Run Find-NettingPairs, then $pair = Select-NettingPair -Index 1. No database connection has been opened by loading this file.'
