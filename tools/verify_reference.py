#!/usr/bin/env python3
# verify_reference.py — protocol §7.3: an INDEPENDENT implementation recomputes
# aggregates straight from the dataset text (different code path from the
# generator, which computes GT during emission). Agreement proves the GT file.
# Run on a small tier (e.g. 1M rows) — it parses every line.
# Usage: verify_reference.py DATASET GTFILE
import sys
from decimal import Decimal, ROUND_HALF_UP

def fmt10(v):
    a = -v if v < 0 else v
    return f"{'-' if v < 0 else ''}{a // 10}.{a % 10}"

def main():
    ds, gtp = sys.argv[1], sys.argv[2]
    agg = {}
    with open(ds, "rb") as f:
        for raw in f:
            name, _, t = raw[:-1].rpartition(b";")
            t10 = int(t.replace(b".", b""))
            e = agg.get(name)
            if e is None:
                agg[name] = [t10, t10, t10, 1]  # sum10, min10, max10, count
            else:
                e[0] += t10
                if t10 < e[1]:
                    e[1] = t10
                if t10 > e[2]:
                    e[2] = t10
                e[3] += 1
    out = []
    for name in sorted(agg.keys()):
        s, mn, mx, c = agg[name]
        mean = (Decimal(s) / (Decimal(c) * 10)).quantize(
            Decimal("0.01"), rounding=ROUND_HALF_UP)
        out.append(f"{name.decode('utf-8')}={fmt10(mn)}/{mean}/{fmt10(mx)}")
    mine = ("\n".join(out) + "\n").encode("utf-8")
    theirs = open(gtp, "rb").read()
    if mine == theirs:
        print("VERIFY-PASS: independent recomputation matches GT")
    else:
        print("VERIFY-FAIL")
        a, b = mine.splitlines(), theirs.splitlines()
        print(f"mine_lines={len(a)} gt_lines={len(b)}")
        for i in range(min(len(a), len(b))):
            if a[i] != b[i]:
                print(f"first diff line {i}: mine={a[i]!r} gt={b[i]!r}")
                break
        sys.exit(1)

if __name__ == "__main__":
    main()
