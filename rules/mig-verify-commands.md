# Migration verification: one run per environment, one zip each

Read-only. Nothing is changed in any database. Run dev, then UAT, and send back the two zips.

Script: `D:\taomish\compare-db-tool\rules\mig-verify.ps1`. It runs 9 rules one after the other (about 5 to 15 minutes in total), writes one folder, adds `MIGRATION_VERIFY_SUMMARY.md` (one line per rule: PASS / FAIL / ERROR) and makes one zip: `D:\taomish\compare-db-tool\out\mig-verify-<env>-<time>.zip`.

## Dev

```powershell
Set-Location D:\taomish\compare-db-tool
git pull --ff-only origin stable
$env:JAVA_HOME = 'D:\software\jdk-21.0.7'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
.\rules\mig-verify.ps1 -TargetEnv postgres-dev -Tenant '227cd5f5-4498-4dba-bda9-05b8edc41113'
```

## UAT

```powershell
Set-Location D:\taomish\compare-db-tool
git pull --ff-only origin stable
$env:JAVA_HOME = 'D:\software\jdk-21.0.7'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
.\rules\mig-verify.ps1 -TargetEnv postgres-uat -Tenant '227cd5f5-4498-4dba-bda9-05b8edc41113'
```

The last line printed is `SEND THIS ZIP: ...`. Add `-WithLegacy` to also run the two legacy-MySQL object-gap rules (needs `mysql-oprdb02`, slower).

## What it checks

| Rule | Question | Issues |
|---|---|---|
| `target-identity` | Which database is this | - |
| `mig-verify-01-checks` | 23 known migration problems, PASS/FAIL each | I04 I07 I09 I11 I14 I16 I17 I18 I20 I22 I24 I25 I27 I28 I29 I32 I36 |
| `mig-verify-02-detail` | Rows behind BU, status, spot case, spellings | I18 I23 I24 |
| `mig-lal-01-check` | latest_active_lot equals the rule for every BU; triggers enabled | I20 I21 |
| `mig-recon-01-check` | Recon snapshots built before the cache was filled | I20 I27 |
| `recon-snapshot-columns-01-status-all-bus` | Recon snapshot columns, builders, refresh per BU | recon |
| `mig-verify-03-typefix` | Lots and price columns are double, not numeric(18,4) | I08 |
| `mig-verify-04-spot-case` | Spot id letter case in mapping tables | I23 |
| `mig-verify-05-applied-status` | Valuation dates, trade-id counters, masters (md5), pipeline config | I06, XOGA-747/750 |

Exit code per rule: 0 PASS, 1 a check failed, 2 error (a failed or partial query proves nothing).

Dev only: `.\compare.ps1 --rules rules\schema-02-structure-dev-vs-uat.xml --export none` compares dev and UAT structure (run once, it reads both).

## Not covered yet (next rules, to be built)

Legacy-vs-new row counts per table and BU; sampled value compare on key tables; I01 China futures by underlying; I02 clone zero dates; I12 `is_latest_version`; I13 `lots_to_be_netted`; I06 trade-id counter against highest used id per BU (PR 129 risk). They will be added to the `$steps` list in `mig-verify.ps1`.

## Fixes if a rule fails (preview first, you decide)

`mig-lal-02-fill.json` (cache), `mig-recon-02-rebuild.json` (recon), `spot-case-fix-dev.json` / `spot-case-fix-uat.json`, `combined-var-load*.json`.

## Rerun only what failed (after fixes)

```powershell
Set-Location D:\taomish\compare-db-tool
git pull --ff-only origin stable
$env:JAVA_HOME = 'D:\software\jdk-21.0.7'
$env:Path = "$env:JAVA_HOME\bin;$env:Path"
.\rules\mig-verify.ps1 -TargetEnv postgres-dev -FromZip 'C:\Users\Unnathy\Downloads\mig-verify-postgres-dev-20261130-090338.zip'
```

`-FromZip` reads the earlier summary and runs only the rules whose exit was not 0. Or name them: `-Only mig-verify-01-checks,mig-recon-01-check`. The zip is named `...-rerun.zip`.
