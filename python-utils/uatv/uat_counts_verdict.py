#!/usr/bin/env python3
"""Verdict for rule uatv-05: legacy MySQL counts vs UAT PG counts, per target table + BU.
python uat_counts_verdict.py <folder with the rule's CSV files> [--out count_verdict.csv]
Finds the two CSV files by their header (source: target_table,bu,source_table,row_count; target: target_table,bu,row_count), also inside the rule's zip.
Same rules as D:\oga\migration-v2\verification\04_compare_counts.py (fan-out, merged, excluded BUs), plus: tables only in UAT are INFO (app tables, not migrated),
and KNOWN differences that were explained and accepted. Exit 1 on any MISSING / MISMATCH / EXCLUDED_BU_LOADED. Column fix_hint says what to do."""
import csv, io, sys, zipfile
from collections import defaultdict
from pathlib import Path

EXCLUDED = {"alm", "coc", "cof", "oad", "odr", "spc"}
FANOUT = {"valuation_date_table", "cso_zero_rate_curve_table"}
MERGED = {"futures_last_actual_price_table", "barrier_futures_price_table", "traders_vol_surf_fixed_table",
          "cloned_traders_vol_surf_fixed_table", "traders_vol_surf_float_table", "traders_correl_surf_table"}
# (table, bu) -> exact allowed difference (target - source) with the reason
KNOWN = {("security_settlement_value_table", "pg7"): (-147, "147 duplicate (security_id, value_date) keys in MySQL, kept one (migration report 3.3)")}


def read_csvs(folder):
    texts = []
    for p in Path(folder).rglob("*.csv"):
        texts.append((p.name, p.read_text(encoding="utf-8-sig")))
    for z in Path(folder).rglob("*.zip"):
        with zipfile.ZipFile(z) as zf:
            for n in zf.namelist():
                if n.lower().endswith(".csv"):
                    texts.append((n, zf.read(n).decode("utf-8-sig")))
    return texts


def main():
    folder = sys.argv[1]
    out = Path(sys.argv[sys.argv.index("--out") + 1]) if "--out" in sys.argv else Path(folder) / "count_verdict.csv"
    src_rows, tgt_rows = None, None
    seen_src = set()   # the rule may write the source counts in several chunk files; each file also sits inside the rule zip, so skip identical text
    for name, text in read_csvs(folder):
        head = text.splitlines()[0].strip().lower().replace('"', "").replace(" ", "") if text.strip() else ""
        if head.startswith("target_table,bu,source_table,row_count"):
            if text not in seen_src:
                seen_src.add(text)
                src_rows = (src_rows or []) + list(csv.DictReader(io.StringIO(text)))
        elif head.startswith("target_table,bu,row_count") and tgt_rows is None:
            tgt_rows = list(csv.DictReader(io.StringIO(text)))
    if src_rows is None or tgt_rows is None:
        print("ERROR: source and/or target count CSV not found under", folder); sys.exit(2)
    n = lambda v: int(float(v or 0))
    src, src_tables = defaultdict(int), defaultdict(set)
    for r in src_rows:
        t = r["target_table"].replace("(join only) ", "")
        if t.startswith("(join"):
            continue
        b = (r["bu"] or "").strip().lower()
        src[(t, b)] += n(r["row_count"]); src_tables[t].add(b)
    tgt, tgt_tables = {}, defaultdict(set)
    for r in tgt_rows:
        b = (r["bu"] or "").strip().lower()
        tgt[(r["target_table"], b)] = n(r["row_count"]); tgt_tables[r["target_table"]].add(b)
    res = []
    for t in sorted(set(src_tables) | set(tgt_tables)):
        s_bus, t_bus = src_tables.get(t, set()), tgt_tables.get(t, set())
        if not s_bus:
            res.append([t, "(all)", 0, sum(tgt[(t, b)] for b in t_bus), "", "INFO", "table only in UAT (application table, not migrated)", ""]); continue
        s_total, t_total = sum(src[(t, b)] for b in s_bus), sum(tgt[(t, b)] for b in t_bus)
        if t_bus <= {""} and s_bus <= {""} or t in MERGED:
            if t in MERGED:
                st = "OK" if t_total == s_total else ("MISSING" if t_total == 0 else "CHECK")
                note, hint = "merged BU tables: target may be lower only by cross-BU duplicates", "CHECK: compare distinct keys (migration-v2 06_targeted_checks.sql)"
            else:
                st = "OK" if s_total == t_total else ("MISSING" if t_total == 0 else "MISMATCH")
                note, hint = "table without business_unit: totals", ""
            res.append([t, "(all)", s_total, t_total, t_total - s_total, st, note, hint if st != "OK" else ""]); continue
        for b in sorted(s_bus | t_bus):
            s, g = src.get((t, b), 0), tgt.get((t, b), 0)
            hint = ""
            if b in EXCLUDED and g:
                st, note = "EXCLUDED_BU_LOADED", "excluded BU must not be in the target"; hint = f"-- review then: DELETE FROM opera.{t} WHERE lower(business_unit) = '{b}';"
            elif t in FANOUT and b not in s_bus and g:
                st, note = "OK", "fan-out copy of the shared source row(s)"
            elif (t, b) in KNOWN and g - s == KNOWN[(t, b)][0]:
                st, note = "OK", "accepted: " + KNOWN[(t, b)][1]
            elif s == g:
                st, note = "OK", ""
            elif g == 0:
                st, note = "MISSING", "slice not loaded"; hint = f"reload slice {t} / {b} with its loader (see Opera_Migration_Scope_Tracker.xlsx); scope is empty so a plain load is safe"
            elif s == 0:
                st, note = "MISMATCH", "UAT has rows the legacy source does not (created after the load?)"; hint = "check created_by / created_timestamp of the extra rows"
            else:
                st, note = "MISMATCH", ("UAT has more rows" if g > s else "UAT has fewer rows"); hint = f"find the keys: compare-db-tool rule on {t} / {b} (key = business key), then reload only those"
            res.append([t, b or "(none)", s, g, g - s, st, note, hint])
    order = {"EXCLUDED_BU_LOADED": 0, "MISSING": 1, "MISMATCH": 2, "CHECK": 3, "INFO": 8}
    res.sort(key=lambda r: (order.get(r[5], 9), r[0], r[1]))
    with open(out, "w", encoding="utf-8", newline="") as f:
        w = csv.writer(f); w.writerow(["target_table", "bu", "source_rows", "target_rows", "diff", "status", "note", "fix_sql"]); w.writerows(res)
    summary = defaultdict(int)
    for r in res:
        summary[r[5]] += 1
    print("COUNTS:", dict(sorted(summary.items())))
    for r in res:
        if r[5] in ("EXCLUDED_BU_LOADED", "MISSING", "MISMATCH", "CHECK"):
            print(f"  {r[5]:18} {r[0]:45} {r[1]:7} source={r[2]:>11} uat={r[3]:>11}")
    print("verdict file:", out)
    sys.exit(1 if any(r[5] in ("EXCLUDED_BU_LOADED", "MISSING", "MISMATCH") for r in res) else 0)


main()
