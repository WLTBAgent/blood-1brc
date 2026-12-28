#!/usr/bin/env python3
# bench100m.py — Pi 5 RAM tier: 100M rows, hot page cache, banked R2 binaries.
# Methodology: dataset generated on-device (deterministic seed 0xB100D), prefix
# hash must equal the banked 10M dataset (provenance), GT independently
# recomputed, cache explicitly warmed, then 5 interleaved timed rounds
# (go, rust, blood rotate each round), checker gate after every run.
import subprocess, time, os, json, hashlib, sys

EXP = "/home/benchy/exp"
DS = f"{EXP}/dataset/measurements-100m.txt"
GT = f"{EXP}/dataset/gt-100m.txt"
OUTDIR = f"{EXP}/bench100m"
TOOLS = f"{EXP}/tools"
PREFIX_SHA_EXPECT = "f881f1398fd4435da9b8f6b43777fc7a90ce8f6dbc3243a72c7f9564c1ecee21"
PREFIX_BYTES = 173591003  # == size of the banked 10M dataset (stream prefix)
BINARIES = [
    ("go",    f"{EXP}/go/go-1brc-r2"),
    ("rust",  "/tmp/b1rc2"),
    ("blood", f"{EXP}/bloodwork/1brc"),
]
ROUNDS = 5
os.makedirs(OUTDIR, exist_ok=True)

def sh(cmd):
    return subprocess.run(cmd, shell=True, capture_output=True, text=True)

def therm():
    t = sh("vcgencmd measure_temp").stdout.strip()
    h = sh("vcgencmd get_throttled").stdout.strip()
    return f"{t}; {h}"

print(f"PHASE prefix-sha {time.strftime('%H:%M:%S')}", flush=True)
with open(DS, "rb") as f:
    head = f.read(PREFIX_BYTES)
psha = hashlib.sha256(head).hexdigest()
print("prefix-sha", psha)
if psha != PREFIX_SHA_EXPECT:
    print("PREFIX-SHA-FAIL"); sys.exit(1)
print("PREFIX-SHA-PASS (first 173591003 bytes == banked 10M dataset)", flush=True)

print(f"PHASE verify {time.strftime('%H:%M:%S')}", flush=True)
r = sh(f"python3 {TOOLS}/verify_reference.py {DS} {GT}")
print((r.stdout.strip() or r.stderr.strip())[:400], flush=True)
if "VERIFY-PASS" not in r.stdout:
    print("VERIFY-FAIL"); sys.exit(1)

print(f"PHASE warm {time.strftime('%H:%M:%S')}", flush=True)
t0 = time.perf_counter()
sh(f"cat {DS} > /dev/null")
print(f"cache-warm cat: {time.perf_counter()-t0:.2f}s", flush=True)

results = {n: [] for n, _ in BINARIES}
for rnd in range(1, ROUNDS + 1):
    for name, binpath in BINARIES:
        outfile = f"{OUTDIR}/out-{name}.txt"
        t0 = time.perf_counter()
        p = subprocess.Popen([binpath, DS], stdout=open(outfile, "wb"))
        _, status, ru = os.wait4(p.pid, 0)
        wall = time.perf_counter() - t0
        rc = os.waitstatus_to_exitcode(status)
        p.returncode = rc  # already reaped via wait4
        tc0 = time.perf_counter()
        c = subprocess.run(["python3", f"{TOOLS}/check_output.py", GT, outfile],
                           capture_output=True, text=True)
        cwall = time.perf_counter() - tc0
        ok = (rc == 0 and c.returncode == 0)
        rec = {"round": rnd, "wall_s": round(wall, 4),
               "maxrss_mb": round(ru.ru_maxrss / 1024, 1),
               "check_s": round(cwall, 3), "check": "PASS" if ok else "FAIL",
               "therm": therm()}
        results[name].append(rec)
        print(f"R{rnd} {name}: wall={wall:.3f}s rss={rec['maxrss_mb']}MB "
              f"check={rec['check']} ({cwall:.2f}s) {rec['therm']}", flush=True)
        if not ok:
            print(f"FATAL {name} rc={rc} stderr:", c.stderr[:400], flush=True)
            sys.exit(1)

summary = {
    "tier": "pi5-100m-hot-cache", "dataset": DS,
    "dataset_bytes": os.path.getsize(DS),
    "gt_sha256": hashlib.sha256(open(GT, "rb").read()).hexdigest(),
    "prefix_sha256": psha, "rounds": ROUNDS, "results": results,
    "binaries": {n: {"path": bp, "bytes": os.path.getsize(bp),
                     "sha256": hashlib.sha256(open(bp, "rb").read()).hexdigest()}
                 for n, bp in BINARIES},
}
with open(f"{OUTDIR}/summary.json", "w") as f:
    json.dump(summary, f, indent=1)
print("SUMMARY-WRITTEN", flush=True)
for name, _ in BINARIES:
    walls = sorted(r["wall_s"] for r in results[name])
    print(f"{name}: median={walls[len(walls)//2]:.3f}s all={[round(w,3) for w in walls]}", flush=True)
print("BENCH-100M-DONE")
