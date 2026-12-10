"""Trade-level compare of the settle Recon: legacy CSV (DBeaver export of the legacy cache) vs new CSV (rule recon-cmp-02 trades.csv).

Runs on the local machine only; nothing is uploaded. Usage:
  python -I compare_recon_trades.py LEGACY.csv NEW.csv OUT_DIR [--tol 0.01]

LEGACY.csv: comma or tab separated, with or without header. Without a header the column order must be the one of
  query Q5 in D:/oga/analysis/recon-cfs-parity-2026-12-10/legacy-cfs-recon-summary-dbeaver.sql (same as COLS below).
NEW.csv: trades.csv written by compare-db-tool rule recon-cmp-02-cfs-trade-level (header).
Key = trade_id, security_id. Rows sharing a key are summed and their counts compared.
Memory: both sides are held as compact tuples (about 1 to 2 GB for 1.2 million rows each).

Writes OUT_DIR/SUMMARY.txt (funnel, totals, groups, top differences), diffs.csv (every differing numeric cell),
only_legacy.csv, only_new.csv. Text columns: a difference is counted per column with one example (contract_month
differs in format on every row: new H27.H27, legacy H7.H7).
"""
import collections
import csv
import os
import sys

COLS = ["trade_id", "security_id", "deal_status", "derivative_type", "contract_month", "netting_status",
        "original_lots", "active_lots", "original_premium", "settle_price", "premium_paid", "mtm_usd", "mtm_nc",
        "cumulative_mtm_usd", "cumulative_mtm_nc", "market_value"]
TEXT = ["deal_status", "derivative_type", "contract_month", "netting_status"]
NUM = COLS[6:]
TOL = {"original_lots": 0.0001, "active_lots": 0.0001, "original_premium": 0.000001, "settle_price": 0.000001}

csv.field_size_limit(10 ** 8)


def reader(path):
    f = open(path, encoding="utf-8-sig", newline="")
    first = f.readline()
    delim = "\t" if first.count("\t") > first.count(",") else ","
    f.seek(0)
    r = csv.reader(f, delimiter=delim)
    head = next(r)
    names = [h.strip().strip('"').lower() for h in head]
    if names[:2] == ["trade_id", "security_id"]:
        missing = [c for c in COLS if c not in names]
        if missing:
            sys.exit(f"{path}: columns missing {missing}")
        idx = [names.index(c) for c in COLS]
        rows = r
    else:
        if len(head) != len(COLS):
            sys.exit(f"{path}: no header and {len(head)} columns, expected {len(COLS)} in this order: {COLS}")
        idx = list(range(len(COLS)))
        rows = _chain(head, r)
    for row in rows:
        if row:
            yield [row[i] if i < len(row) else "" for i in idx]


def _chain(first, rest):
    yield first
    yield from rest


def num(v):
    v = v.strip()
    if v in ("", "\\N", "NULL", "null", "None"):
        return 0.0
    return float(v)


def main():
    a = sys.argv[1:]
    tol = 0.01
    if "--tol" in a:
        i = a.index("--tol"); tol = float(a[i + 1]); del a[i:i + 2]
    if len(a) != 3:
        sys.exit(__doc__)
    legacy_path, new_path, out = a
    os.makedirs(out, exist_ok=True)

    L = {}
    lrows = 0
    for r in reader(legacy_path):
        lrows += 1
        k = (r[0].strip(), r[1].strip())
        nums = [num(v) for v in r[6:]]
        e = L.get(k)
        if e is None:
            L[k] = (1, tuple(t.strip().lower() for t in r[2:6]), tuple(nums))
        else:
            L[k] = (e[0] + 1, e[1], tuple(x + y for x, y in zip(e[2], nums)))
    print(f"legacy loaded: {lrows:,} rows, {len(L):,} keys", flush=True)

    N = {}
    nrows = 0
    for r in reader(new_path):
        nrows += 1
        k = (r[0].strip(), r[1].strip())
        nums = [num(v) for v in r[6:]]
        e = N.get(k)
        if e is None:
            N[k] = (1, tuple(t.strip().lower() for t in r[2:6]), tuple(nums))
        else:
            N[k] = (e[0] + 1, e[1], tuple(x + y for x, y in zip(e[2], nums)))
    print(f"new loaded: {nrows:,} rows, {len(N):,} keys", flush=True)

    only_l = [k for k in L if k not in N]
    only_n = [k for k in N if k not in L]
    col_diffs = collections.Counter()
    text_diffs = collections.Counter()
    text_example = {}
    diff_keys = []
    totals_l = [0.0] * len(NUM)
    totals_n = [0.0] * len(NUM)
    for e in L.values():
        totals_l = [x + y for x, y in zip(totals_l, e[2])]
    for e in N.values():
        totals_n = [x + y for x, y in zip(totals_n, e[2])]
    w = csv.writer(open(os.path.join(out, "diffs.csv"), "w", newline="", encoding="utf-8"))
    w.writerow(["trade_id", "security_id", "deal_status", "derivative_type", "netting_status", "column", "legacy", "new", "delta"])
    for k, le in L.items():
        ne = N.get(k)
        if ne is None:
            continue
        cells = []
        if le[0] != ne[0]:
            cells.append(("row_count", le[0], ne[0]))
        for i, c in enumerate(NUM):
            x, y = le[2][i], ne[2][i]
            t = TOL.get(c, tol)
            if abs(x - y) > max(t, 1e-12 * max(abs(x), abs(y))):
                cells.append((c, x, y))
        for i, c in enumerate(TEXT):
            if le[1][i] != ne[1][i]:
                text_diffs[c] += 1
                text_example.setdefault(c, (k, le[1][i], ne[1][i]))
        if cells:
            for c, x, y in cells:
                col_diffs[c] += 1
                w.writerow([k[0], k[1], ne[1][0], ne[1][1], ne[1][3], c, x, y, y - x])
            mi = NUM.index("mtm_usd")
            diff_keys.append((k, ne[1], ne[2][mi] - le[2][mi], cells))
    diff_keys.sort(key=lambda d: -abs(d[2]))

    for name, keys, src in (("only_legacy.csv", only_l, L), ("only_new.csv", only_n, N)):
        ow = csv.writer(open(os.path.join(out, name), "w", newline="", encoding="utf-8"))
        ow.writerow(["trade_id", "security_id", "rows"] + TEXT + NUM)
        for k in keys:
            e = src[k]
            ow.writerow([k[0], k[1], e[0]] + list(e[1]) + [round(v, 6) for v in e[2]])

    def grp(keys, src):
        return collections.Counter((src[k][1][0], src[k][1][1], src[k][1][3]) for k in keys)

    lines = [
        f"legacy  {legacy_path}: rows {lrows:,}, keys {len(L):,}",
        f"new     {new_path}: rows {nrows:,}, keys {len(N):,}",
        f"keys only legacy {len(only_l):,}, only new {len(only_n):,}, in both {len(L) - len(only_l):,}",
        f"keys in both with a numeric or row-count difference: {len(diff_keys):,} (tolerance {tol} money, see TOL for lots and prices)",
        "differing keys per column: " + (", ".join(f"{c} {n:,}" for c, n in col_diffs.most_common()) or "none"),
        "text columns differing: " + ("; ".join(f"{c} {n:,} e.g. {text_example[c]}" for c, n in text_diffs.most_common()) or "none"),
        "totals legacy / new / delta:",
    ]
    for i, c in enumerate(NUM):
        lines.append(f"  {c}: {totals_l[i]:,.4f} / {totals_n[i]:,.4f} / {totals_n[i] - totals_l[i]:,.4f}")
    lines.append("differing keys by (deal status, derivative type, netting status):")
    for g, n in collections.Counter((d[1][0], d[1][1], d[1][3]) for d in diff_keys).most_common(30):
        lines.append(f"  {g}: {n:,}")
    lines.append("only legacy by (deal status, derivative type, netting status): " + str(grp(only_l, L).most_common(10)))
    lines.append("only new by (deal status, derivative type, netting status): " + str(grp(only_n, N).most_common(10)))
    lines.append("largest 30 MTM USD differences:")
    for k, t, d, cells in diff_keys[:30]:
        lines.append(f"  {k[0]} | {k[1]} | {t[0]} {t[1]} {t[3]} | dMTM {d:,.4f} | "
                     + ", ".join(f"{c} {x:,.6f}->{y:,.6f}" for c, x, y in cells[:5]))
    text = "\n".join(lines) + "\n"
    open(os.path.join(out, "SUMMARY.txt"), "w", encoding="utf-8").write(text)
    print(text)


if __name__ == "__main__":
    main()
