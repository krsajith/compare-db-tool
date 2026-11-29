# Netting integrity: acceptance criteria and database verification

For commands that discover actual Security ID/counterparty BUY/SELL pairs and automatically use captured quantities/versions, start with [netting-full-commands.md](netting-full-commands.md). It uses `netting-00-pairs.xml` and the dot-sourced `netting-session.ps1` helper. The original lower-level rules below remain directly usable.

For backend PR 348 and UI PR 245. These rules are read-only and target the actual JPA tables `opera.netting_id_table` and `opera.netting_id_cancelled_table`, not the older similarly named history tables. They do not submit uploads, net trades, cancel trades, repair records or prove UI validation by themselves. Perform business actions through the deployed UI/API; run these rules before/after those actions.

## Rules and verdicts

| Rule | Question | PASS means |
|---|---|---|
| `netting-01-candidates.xml` | Which eligible BUY/SELL trades could be used? | Exactly one valuation record and potential compatible fixtures were found. This is discovery, not a netting test. |
| `netting-02-capture-state.xml` | What was the exact business state before the action? | Selected trades exist with one clone and latest source version; five table fingerprints were captured. This alone does not prove no mutation. |
| `netting-03-unchanged.xml` | Did preview/rejection leave persisted business data unchanged? | Counts and full-row hashes of all five scoped tables match the captured baseline. Use the helper below. |
| `netting-04-event.xml` | Did one source trade in a successful batch conserve signed lots? | Source, clone, history, synthetic clone/source and current active-lots rows match independent expected quantities/dates. Batch has the exact expected trade count and quantity. Run once per affected source trade. |
| `netting-05-cancel.xml` | Did cancel restore quantities and metadata correctly? | Source/clone restore the expected state, cancelled history keeps the event snapshot, active history is removed, and that trade's synthetic rows are removed. Run once per affected source trade. |

Every XML has expectations, explicit full exports for small evidence queries, and a ZIP. Exit 0 means those expectations passed; exit 1 means failure; exit 2/PARTIAL is inconclusive. Read `SUMMARY.md`, `FINDINGS.md`, then `EXPECTATIONS.md`. Send the generated ZIP. Timings are printed and saved automatically; use the complete-rule total rather than adding overlapping step durations.

## Fixture criteria

Use dev/UAT after deploying both fixes, in a quiet test scope. No tests have been run against a database by the agent. A `--check` command below is for you to run; it connects to prepare/EXPLAIN queries. Offline `--validate` does not prove PostgreSQL syntax, installed tables, data or application behavior.

Select original source trades with:

- Same tenant, BU, Security ID, counterparty and subportfolio on both sides; same derivative type and contract month for bulk instructions.
- Nonzero `lots_to_be_netted`, Live or NULL deal status, and Security ID maturity date >= the BU valuation settlement date.
- Proper BUY-positive and SELL-negative source lots. Record original lots, current remaining lots, cumulative netted lots and latest version before acting.
- Exact contract numbers and premiums from the exported candidates, not guessed display values. Bulk matches contract/type/month/price, then allocates underlying trades FIFO.
- For a controlled single-underlying-trade test, `contract_lookup_rows` in `fixtures.csv` should be 1. If it is greater, choose another contract/price or account for every underlying trade actually selected; these examples assume one underlying trade per contract/price. Zero is normal when capturing a fully consumed trade before a replay test.
- For shared-BUY tests, use two **different SELL contract numbers**; for shared-SELL tests use two **different BUY contract numbers**. Different Trade IDs under the same contract can still hit the identical-pair guard. Merely changing lots or price does not change the duplicate key.
- Prefer fresh bookings with cumulative netted lots zero. Old positive SELL cumulative values are historical defects that these PRs do not backfill; a fresh event may expose that bad baseline. Do not change signs in the expected inputs to hide it.
- For date coverage, use a naturally configured valuation value date different from calendar today; also record the settlement date separately. Do not alter valuation configuration just for this check.

Discovery returns up to 20 groups and up to 10 trades per side per group; it is a bounded suggestion list, not the complete eligible population. `lookup_rows_in_sample_groups` is only a hint within those groups. The full contract lookup count comes from capture-state. Unrepresented/NULL-month FX cases need their own fixtures; this discovery intentionally requires a populated contract month.

## First run: find fixtures and capture a baseline

PowerShell, from the tool checkout:

```powershell
Set-Location D:\taomish\compare-db-tool
$env:JAVA_HOME = 'D:\software\jdk-21.0.7'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
$target = 'postgres-uat' # use postgres-dev for dev
$tenant = '227cd5f5-4498-4dba-bda9-05b8edc41113' # verify your tenant
$bu = 'CFS'
./compare.ps1 --rules rules/netting-01-candidates.xml --target-env $target --validate
./compare.ps1 --rules rules/netting-01-candidates.xml --target-env $target --check --param "tenant=$tenant" --param "bu=$bu"
./compare.ps1 --rules rules/netting-01-candidates.xml --target-env $target --export none --param "tenant=$tenant" --param "bu=$bu"
```

Optionally narrow discovery with `--param security=ACTUAL-SECURITY-ID`. Read `candidates.csv` and `valuation.csv` in the printed result folder. Supply actual IDs below; the placeholders are not real test trades.

```powershell
$buy = 'ACTUAL-BUY-TRADE-ID'
$sell1 = 'ACTUAL-FIRST-SELL-TRADE-ID'
$sell2 = 'ACTUAL-SECOND-SELL-TRADE-ID'
$scope = @('--param', "tenant=$tenant", '--param', "bu=$bu", '--param', "tradeA=$buy", '--param', "tradeB=$sell1", '--param', "tradeC=$sell2")
./compare.ps1 --rules rules/netting-02-capture-state.xml --target-env $target --export none @scope
```

Read `fixtures.csv` for signed pre-action quantities and versions. Copy the exact printed path to `state.csv` as the baseline. For two trades, repeat `$sell1` as `tradeC`. For a single excluded/unaffected trade, set all three trade parameters to that same ID; roots are deduplicated. Capture fresh baselines before each action. Save the UI/backend build identifiers, upload workbook, preview result and perform response/Netting ID alongside the rule output.

## Acceptance matrix

Quantities below assume fresh BUY +10 and SELL -10 fixtures unless stated. Use actual signed baseline values in the rules. Do not reset quantities by SQL between cases: cancel through the application where supported, or use fresh fixtures. Source versions continue increasing after cancel.

| Case | UI/API action and expected behavior | Database gate |
|---|---|---|
| T01 | Preview valid netting of 4; do not perform. | Capture before preview; unchanged helper must PASS. |
| T02 | Trade Netting: net 4. | Event rule for BUY: active 6, netted +4, history active +10. SELL: active -6, netted -4, history active -10. Both histories have the value date. |
| T03 | Bulk Netting: one row netting 4 with fresh fixtures. | Same gates as T02. This proves both entry paths share correct writes. |
| T04 | Net the remaining 6 after T02/T03. | Remaining zero; cumulative BUY +10 / SELL -10. New history active +6/-6, event lots +6/-6. Two events for one trade are valid partial netting, not double netting. |
| T05 | Single bulk row requests 11 against 10. | Preview error, no successful affected pairing. Baseline unchanged after preview; if the UI blocks perform, record that behavior. Any authorized direct rejected request must leave business state unchanged too. |
| T06 | Identical B/S1 row repeated, each requesting 10. | Later normalized pair is duplicate/excluded. First row may execute once. Event has two distinct source rows and batchLots=10, never 20. Do not require the entire batch to fail. |
| T07 | Shared BUY B=10: B/S1 requests 6; B/S2 requests 6. | Second row gets BUY remaining-lots error. With valid rows performed, only first pair nets 6: B=4, S1=-4, S2 unchanged. Event expectedTrades=2, batchLots=6. Capture S2 alone beforehand and run unchanged for S2 afterward. |
| T08 | Shared SELL S=-10: B1/S requests 6; B2/S requests 6. | Symmetric SELL remaining-lots error; only first pair nets 6. Capture B2 alone to prove it stayed unchanged. |
| T09 | Shared BUY B=10: B/S1 requests 4; B/S2 requests 6. | Both valid; B becomes 0. Three source history rows: B +10, S1 -4, S2 -6. Event expectedTrades=3, batchLots=10; B eventLots=10, SELL eventLots=4 or 6 respectively. |
| T10 | Decimal shared allocation: 1 available, rows 0.333333 and 0.666667. | Exactly 1 consumed; signed values balance at six places, no extra consumption. Use compatible three-trade fixtures. |
| T11 | Re-upload fully consumed pair after T04. | No second successful event; capture the consumed trades immediately before retry, then unchanged helper must PASS. Progress/audit logs may be added and are deliberately outside fingerprints. |
| T12 | Cancel first/only event. | Cancel rule: original active lots restored, cumulative netted zero, clone ID/date NULL, cancelled history retains signed event and pre-event snapshot; synthetic rows removed. |
| T13 | Net 4, then 3 on the same original pair; cancel only the second/latest batch. | Restores active +6/-6, cumulative +4/-4; clone points to first event's ID/date. Cancel rule uses restoredSigned=+6/-6 and eventLots=3. First event remains active. |
| T14 | Confirm netting when valuation date differs from today. | Event rule expects valueDate for original clone/history and synthetic clone; synthetic source transaction date uses settlementDate. Older-client calendar date input must not override it. |
| T15 | Two simultaneous requests each try to consume 6 from the same initial 10. | Combined committed quantity never exceeds 10. Under current serialization/revalidation, a later full request for 6 should fail after only 4 remain. Verify winning event(s), and compare a post-winner baseline with state after a later rejected retry. Preserve both request responses. Final SQL alone cannot prove overlapping execution or lock waiting. |
| T16 | Failure after a write / transaction rollback (requires controlled application-level fault injection). | Business state unchanged against baseline; independently committed progress logs may remain. Do not manufacture this by editing production data or adding fault SQL to these rules. |

For T06/T07/T08/T09, verify the preview's row errors and accepted rows as well as persisted state. A snapshot hash alone cannot tell whether the UI presented the correct message. A rejected row with other valid rows does not imply an all-or-nothing batch.

## Verify preview/rejection or an excluded trade stayed unchanged

Run against the same environment used to capture `state.csv`, immediately after the action and before any unrelated updates to these trades:

```powershell
./rules/netting-verify-unchanged.ps1 -BaselineCsv 'out\ACTUAL-CAPTURE-FOLDER\state.csv' -TargetEnv $target
```

The helper reads only that local CSV, takes tenant/BU/trade scope and five expected count/hash pairs from it, then runs `netting-03-unchanged.xml`. `-ValidateOnly` validates the constructed invocation offline. Use the original CSV from a successful capture run, not an edited or PARTIAL result. Hashes cover all columns, including UUIDs and audit fields, in source versions, original/synthetic clones, active/cancelled netting history and active-lots rows. Logs/sequence counters are not compared. Keep other work on those trades quiet; otherwise an unrelated edit correctly changes the fingerprint.

## Verify a successful event

Example is illustrative: fresh SELL -10 nets 4, version 0 becomes 1. Replace the event ID, dates, signed pre-action quantity/cumulative total and version with values recorded for your run. Read dates from `valuation.csv`; do not assume they equal this document's sample dates.

```powershell
$id = 'ACTUAL-RETURNED-NETTING-ID'
$valueDate = '2026-11-29'
$settlementDate = '2026-11-30'
./compare.ps1 --rules rules/netting-04-event.xml --target-env $target --export none --param "tenant=$tenant" --param "bu=$bu" --param "trade=$sell1" --param "nettingId=$id" --param beforeSigned=-10 --param cumulativeBefore=0 --param eventLots=4 --param beforeVersion=0 --param "valueDate=$valueDate" --param "settlementDate=$settlementDate" --param expectedTrades=2 --param batchLots=4
```

Repeat for BUY with `trade=$buy`, beforeSigned=10, and its own signed cumulative baseline/version. Run for every affected underlying Trade ID. For a second event after netting 4, SELL uses beforeSigned=-6, cumulativeBefore=-4 and the then-current version. `batchLots` is matched quantity counted once per pair, not the sum of BUY and SELL magnitudes. `eventLots` is the allocation of this single trade, which may span several pairs. `expectedTrades` counts distinct source Trade IDs, not pairs, synthetic trades or Excel rows.

Missing rows or duplicate join rows fail the comparison; an empty actual result cannot give PASS. Dates are pinned input values, so running after a valuation-date change does not silently change the expected event date. Run immediately after each event: later netting changes the current clone and will correctly fail an earlier event's current-state comparison.

## Verify cancel

First/only event cancellation, using the illustrative SELL -10/net4 above:

```powershell
./compare.ps1 --rules rules/netting-05-cancel.xml --target-env $target --export none --param "tenant=$tenant" --param "bu=$bu" --param "trade=$sell1" --param "cancelledId=$id" --param originalSigned=-10 --param restoredSigned=-10 --param eventLots=4 --param beforeCancelVersion=1 --param "valueDate=$valueDate" --param expectedPriorId= --param expectedTrades=2
```

`expectedPriorId` defaults to empty; omitting its override is equivalent and safest if your shell handles empty arguments differently. With no prior ID the rule expects NULL date; the default expectedPriorDate sentinel is ignored. `beforeCancelVersion` is the latest source version just before cancel, not the version before netting.

For T13, pass `--param restoredSigned=-6 --param eventLots=3 --param beforeCancelVersion=2 --param expectedPriorId=ACTUAL-FIRST-ID --param expectedPriorDate=ACTUAL-FIRST-VALUE-DATE`. Use the original signed lots for `originalSigned`. Repeat for every affected trade. Cancellation is restricted to the latest undoable batch for the tenant/BU; run other cases in a sequence that respects that policy.

## Boundaries and first-pass workflow

These verify new controlled events after deploying the fixes. They do not reconcile the historical 924-extra-record/11-P&L-mismatch incident, backfill old positive SELL history, or compare generated IDs between legacy and Java. Those need the original extracts and aligned snapshots.

The author validated all five rules offline using JDK 21. No live `--check`, query, UI/API action, database write or application test was performed. SQL/table correctness and real output must still be established by your first run. Keep the first step bounded: run candidates, send its ZIP, then pin concrete IDs and quantities before executing business actions. There are no `--allow-prod` or `--apply` commands in this test pack.
