# Netting: complete commands with actual Security ID/counterparty fixtures

Execute the blocks in the same PowerShell session. Commands read databases; they do not net/cancel trades. UI actions are deliberately stated between blocks. Choose actual fixtures from the lookup; no fabricated IDs or hardcoded version numbers are needed. Use an isolated dev/UAT test scope with the fixes deployed. Loading the helper alone opens no connection.

## 1. Setup and find compatible Security ID/counterparty pairs

```powershell
Set-Location D:\taomish\compare-db-tool
git pull --ff-only origin stable
$env:JAVA_HOME = 'D:\software\jdk-21.0.7'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
. .\rules\netting-session.ps1 -TargetEnv postgres-uat -Tenant '227cd5f5-4498-4dba-bda9-05b8edc41113' -BU CFS
Find-NettingPairs
```

Change target/tenant/BU in the setup command if necessary. Lookup displays Index, SecurityID, Counterparty, Subportfolio, BUY/SELL Trade IDs and remaining lots, plus optional second BUY/SELL trades with different contracts. It exports full contract/month/type/prices and valuation dates to `pairs.csv`; the exact output path is printed. Each picked contract/price has one eligible underlying source trade at lookup time. A zero-result discovery FAIL means no controlled fixtures were found under these filters; it is not proof the netting fix failed.

Choose one displayed index, preferably one with SecondSell for the shared-BUY test:

```powershell
$pair = Select-NettingPair -Index 1
$pair | Format-List security_id,counterparty,subportfolio,derivative_type,contract_month,buy_trade,buy_contract,buy_price,buy_lots,sell_trade,sell_contract,sell_price,sell_lots,sell2_trade,sell2_contract,sell2_price,sell2_lots,buy2_trade,value_date,settlement_date
```

On the netting screen select **BU, Security ID and counterparty exactly as printed**, and subportfolio where applicable. Bulk uses the returned contracts/prices/type/month in the uploaded workbook; it derives the underlying trade matches server-side. A shared-trade case needs distinct counterpart contracts; repeating the same contract pair is a different case.

The lookup is bounded to 50 groups and requires populated contract month and counterparty. It is intentionally conservative. If it returns no rows, send its ZIP before broadening the fixture search. You can narrow explicitly: `Find-NettingPairs -Security 'ACTUAL-SECURITY-ID'`.

## 2. Main reported bug: different pairs share one BUY trade

Generate two rows that individually fit BUY availability but collectively exceed it. For BUY=10 and both SELL legs >=6, this produces 6+6. If the selected SELL legs lack enough capacity, the command stops; choose another group with suitable legs.

```powershell
$rows = @(Get-NettingRows -Case SharedBuyOver)
$rows | ConvertTo-Csv -NoTypeInformation
$q = [decimal]$rows[0].lots
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade,$pair.sell2_trade)
$unused = Save-NettingState -Trades @($pair.sell2_trade)
```

Use the printed seven headers/values in an `.xlsx` bulk upload (first worksheet), retaining the row order. These commands print row instructions, not an XLSX file; do not upload a CSV renamed as XLSX. Record the preview. First row must be ready; second must show insufficient BUY lots. **Do not perform yet.** Verify preview did not write anything:

```powershell
Test-NettingUnchanged -Before $before
```

Perform only the accepted first row through the UI. Copy the actual successful Netting ID, then execute:

```powershell
$id = Read-Host 'Paste the successful Netting ID'
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.buy_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.sell_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingUnchanged -Before $unused
```

BUY=10 example: BUY remains +4, first SELL -10 becomes -4, second SELL stays unchanged. Only two original trades enter the event; total matched quantity is 6, not 12. The batch can execute valid rows while excluding invalid rows; expecting the whole batch to remain unchanged after perform would be incorrect.

## 3. Cancel that successful event and verify all five shared fixes

Capture immediately before cancel:

```powershell
$beforeCancel = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Cancel `$id` through the UI, then run:

```powershell
Test-NettingCancel -BeforeEvent $before -BeforeCancel $beforeCancel -CancelledId $id -Trade $pair.buy_trade -Lots $q -ExpectedTrades 2
Test-NettingCancel -BeforeEvent $before -BeforeCancel $beforeCancel -CancelledId $id -Trade $pair.sell_trade -Lots $q -ExpectedTrades 2
```

Expected prior ID/date are taken from the pre-event fixture, so use a clean baseline with correct existing metadata. Fresh unnetted fixtures should have NULL ID/date. Earlier legitimate netting should be restored. The helper reads original/signed remaining lots, cumulative netted lots and versions from CSV; it uses the lookup's value and settlement dates, not calendar today. If valuation changes during testing, stop and start a fresh discovery/capture. These tests do not backfill old bad metadata.

## 4. Exact duplicate pair: process once

After completing/cancelling the prior case, refresh discovery and choose the intended group again:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case Duplicate)
$rows | ConvertTo-Csv -NoTypeInformation
$q = [decimal]$rows[0].lots
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Upload both identical rows. Preview should exclude the later duplicate. Check preview-only state:

```powershell
Test-NettingUnchanged -Before $before
```

Perform the accepted first row, then:

```powershell
$id = Read-Host 'Paste the successful duplicate-case Netting ID'
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.buy_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.sell_trade -Lots $q -BatchLots $q -ExpectedTrades 2
```

There must be one event allocation per source trade, not twice `$q`. The generated quantity fully consumes at least one leg. Before retrying the same workbook, capture current consumed state:

```powershell
$beforeRetry = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Retry upload/preview; affected pair must not succeed again. After that attempted action:

```powershell
Test-NettingUnchanged -Before $beforeRetry
```

Cancel the successful event using section 3, or use fresh fixtures before another positive test. Do not treat a preview failure as proof the perform endpoint independently rejected a payload; keep request/response evidence if directly exercising the API.

## 5. Single row exceeding availability: no successful event

Use a fresh or restored group:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case TooMuch)
$rows | ConvertTo-Csv -NoTypeInformation
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Upload the row. Preview should report insufficient lots and block the affected row. After preview/rejected request:

```powershell
Test-NettingUnchanged -Before $before
```

For two 10-lot legs this generates 11. No successful Netting ID is expected.

## 6. Valid shared BUY allocation: both rows execute

Use fresh/restored fixtures with sufficient SELL quantities:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case SharedBuyValid)
$rows | ConvertTo-Csv -NoTypeInformation
$q1 = [decimal]$rows[0].lots
$q2 = [decimal]$rows[1].lots
$total = $q1 + $q2
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade,$pair.sell2_trade)
```

For BUY=10, rows are 4+6. Preview both ready, perform both, then:

```powershell
$id = Read-Host 'Paste the successful shared-valid Netting ID'
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.buy_trade -Lots $total -BatchLots $total -ExpectedTrades 3
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.sell_trade -Lots $q1 -BatchLots $total -ExpectedTrades 3
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.sell2_trade -Lots $q2 -BatchLots $total -ExpectedTrades 3
```

BUY becomes zero. Its history records the signed quantity before netting, not zero. To cancel, capture all three trades and run the cancel helper for each trade with its respective event quantity (`$total`, `$q1`, `$q2`) and ExpectedTrades=3.

## 7. Shared SELL exhaustion

Choose a group with SecondBuy and sufficient BUY quantities:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case SharedSellOver)
$rows | ConvertTo-Csv -NoTypeInformation
$q = [decimal]$rows[0].lots
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade,$pair.buy2_trade)
$unused = Save-NettingState -Trades @($pair.buy2_trade)
```

Upload/preview: later row should fail SELL availability. Verify preview unchanged before performing:

```powershell
Test-NettingUnchanged -Before $before
```

Perform the accepted first row through the UI, then:

```powershell
$id = Read-Host 'Paste the successful shared-SELL Netting ID'
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.buy_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingEvent -Before $before -NettingId $id -Trade $pair.sell_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingUnchanged -Before $unused
```

## 8. Partial then remaining; Trade Netting and Bulk Netting parity

Use fresh/restored fixtures. Run this once through Trade Netting, then on fresh/restored fixtures through Bulk Netting:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case Partial)
$rows | ConvertTo-Csv -NoTypeInformation
$q = [decimal]$rows[0].lots
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Net `$q` in the UI, then:

```powershell
$id1 = Read-Host 'Paste first partial Netting ID'
Test-NettingEvent -Before $before -NettingId $id1 -Trade $pair.buy_trade -Lots $q -BatchLots $q -ExpectedTrades 2
Test-NettingEvent -Before $before -NettingId $id1 -Trade $pair.sell_trade -Lots $q -BatchLots $q -ExpectedTrades 2
$before2 = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
$remaining = Get-NettingCapacity -Before $before2
$remaining
```

Net precisely `$remaining` using the same original BUY/SELL pair. This amount comes from current captured quantities, not stale discovery values. Then:

```powershell
$id2 = Read-Host 'Paste second Netting ID'
Test-NettingEvent -Before $before2 -NettingId $id2 -Trade $pair.buy_trade -Lots $remaining -BatchLots $remaining -ExpectedTrades 2
Test-NettingEvent -Before $before2 -NettingId $id2 -Trade $pair.sell_trade -Lots $remaining -BatchLots $remaining -ExpectedTrades 2
$beforeCancel = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade)
```

Cancel only `$id2` in the UI, then:

```powershell
Test-NettingCancel -BeforeEvent $before2 -BeforeCancel $beforeCancel -CancelledId $id2 -Trade $pair.buy_trade -Lots $remaining -ExpectedTrades 2
Test-NettingCancel -BeforeEvent $before2 -BeforeCancel $beforeCancel -CancelledId $id2 -Trade $pair.sell_trade -Lots $remaining -ExpectedTrades 2
```

The first event's ID/date and partial cumulative lots must return. Source version numbers are derived from each capture, so cancellation/version increments do not require manually changing command literals. Undo still follows the application's latest-undoable-batch restriction.

## 9. Six-place decimals

On fresh/restored suitable fixtures with at least one BUY lot:

```powershell
Find-NettingPairs
$pair = Select-NettingPair -Index 1
$rows = @(Get-NettingRows -Case Decimal)
$rows | ConvertTo-Csv -NoTypeInformation
$q1 = [decimal]$rows[0].lots
$q2 = [decimal]$rows[1].lots
$total = $q1 + $q2
$before = Save-NettingState -Trades @($pair.buy_trade,$pair.sell_trade,$pair.sell2_trade)
```

Upload 0.333333+0.666667, perform, then run the three event commands from section 6 using these `$q1`, `$q2`, `$total`, `$before` and the actual returned `$id`. Exactly one BUY lot is consumed. To prove the zero/full-netting boundary specifically, choose/book a BUY fixture with exactly one remaining lot; with larger availability the correct remainder is before-minus-one.

## Evidence and limits

Every rule prints its output folder and ZIP path. Send the ZIPs plus uploaded workbook, preview and response IDs. A session capture can be resumed with `$before = Get-Content -Raw 'ACTUAL-SESSION-CAPTURE.JSON' | ConvertFrom-Json` after loading the helper with the same environment/tenant/BU. Do not use a baseline after intervening edits/netting or a valuation-date change.

For concurrency and injected rollback cases, preserve the application request/response timing as well as SQL evidence; final SQL alone does not prove locking. The 16-case matrix and lower-level rule commands remain in `netting-validation-README.md`. These helpers never create/upload Excel files, issue business requests, repair data or connect to production.
