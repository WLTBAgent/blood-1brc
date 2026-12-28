#!/usr/bin/env python3
# gen_dataset.py — protocol §2 deterministic dataset generator.
# Integer-only splitmix64 PRNG => byte-identical output on any machine and any
# Python 3 (no random-module version drift). Writes the dataset AND the ground
# truth aggregates in output-spec format (the checker's reference).
#
# Usage: gen_dataset.py ROWS DATASET_OUT GT_OUT
#   rows=10000000  -> ~130MB dev tier (Pi)
#   rows=1000000000-> ~13GB race tier (EC2, expect 25-40min generation)
#
# Output format per protocol §2: "station;temperature" one fractional digit,
# temperature in [-99.9, 99.9], station <=100 bytes UTF-8, no ';'.
# Rounding rule used by GT (and therefore by the checker): mean = sum10/(count*10),
# quantized to 0.01 with decimal ROUND_HALF_UP (ties away from zero).
# min/max are the exact stored one-decimal values. Sort: station name in byte order.
import sys
from decimal import Decimal, ROUND_HALF_UP

MASK = (1 << 64) - 1
SEED = 0xB100D

class Rng:
    __slots__ = ("s",)
    def __init__(self, seed):
        self.s = seed & MASK
    def next(self):
        s = self.s = (self.s + 0x9E3779B97F4A7C15) & MASK
        z = s
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        return (z ^ (z >> 31))

STATIONS = [f"Station-{i:03d}" for i in range(512)]
for _i, _n in ((7, "Ürümqi"), (33, "São Paulo"), (64, "Kyōto"),
               (128, "Söderhamn"), (256, "Žilina"), (384, "Nuuk")):
    STATIONS[_i] = _n
for _n in STATIONS:
    _b = _n.encode("utf-8")
    assert b";" not in _b and len(_b) <= 100

def fmt10(v):
    sign = "-" if v < 0 else ""
    a = -v if v < 0 else v
    return f"{sign}{a // 10}.{a % 10}"

def main():
    rows = int(sys.argv[1])
    ds_path, gt_path = sys.argv[2], sys.argv[3]
    rng = Rng(SEED)
    nb = [(n + ";").encode("utf-8") for n in STATIONS]
    gt = [[0, 0, 10**9, -10**9] for _ in range(512)]  # count, sum10, min10, max10
    buf = bytearray()
    append = buf.extend
    with open(ds_path, "wb", buffering=1 << 20) as f:
        for _ in range(rows):
            s = rng.next()
            idx = s % 512
            t = (rng.next() % 1999) - 999
            g = gt[idx]
            g[0] += 1
            g[1] += t
            if t < g[2]:
                g[2] = t
            if t > g[3]:
                g[3] = t
            append(nb[idx])
            if t < 0:
                v = -t
                append(b"-")
            else:
                v = t
            append(str(v // 10).encode())
            append(b".")
            append(str(v % 10).encode())
            append(b"\n")
            if len(buf) > (1 << 20):
                f.write(buf)
                buf.clear()
        f.write(buf)
    lines = []
    for n, g in zip(STATIONS, gt):
        cnt, s10, mn, mx = g
        mean = (Decimal(s10) / (Decimal(cnt) * 10)).quantize(
            Decimal("0.01"), rounding=ROUND_HALF_UP)
        lines.append(f"{n}={fmt10(mn)}/{mean}/{fmt10(mx)}")
    lines.sort(key=lambda l: l.split("=", 1)[0].encode("utf-8"))
    with open(gt_path, "w") as f:
        f.write("\n".join(lines) + "\n")
    print(f"rows={rows} dataset={ds_path} gt={gt_path}")

if __name__ == "__main__":
    main()
