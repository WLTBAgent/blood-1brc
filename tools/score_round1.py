#!/usr/bin/env python3
# score_round1.py — protocol §4 scoreboard extractor. Runs on the Pi.
# Reads ~/exp/logs/{go,rust,blood}-steps.jsonl and prints the Round 1 table:
#   build_seconds (sum of build/check commands), step count, repeat-error rate,
#   distinct error signatures, last-pass timestamp.
# Token counts come from the agent harness side (spawn accounting), not here.
import json, os, re, sys, collections

LOGDIR = os.path.expanduser("~/exp/logs")
BUILD_HINTS = ("build", "check", "cargo", "go build", "go vet", "blood")
ERR_PAT = re.compile(r"(error|Error|ERROR|failed|cannot|undefined|mismatch)")

def norm_err(cmd, rc, tail):
    # distinct-error signature: first normalized error-ish line of failed step
    for ln in tail.splitlines():
        if ERR_PAT.search(ln):
            return re.sub(r"\s+", " ", ln.strip())[:100]
    return f"rc={rc} no-error-line"

def load(lang):
    p = os.path.join(LOGDIR, f"{lang}-steps.jsonl")
    if not os.path.exists(p):
        return None
    steps = [json.loads(l) for l in open(p) if l.strip()]
    build_s, build_n, fails, sigs = 0.0, 0, 0, collections.Counter()
    prev_sig = None
    repeat = 0
    for s in steps:
        if any(h in s["cmd"] for h in BUILD_HINTS) and s["rc"] != 2:
            build_n += 1
        if s["rc"] != 0:
            fails += 1
            sig = norm_err(s["cmd"], s["rc"], s.get("tail", ""))
            sigs[sig] += 1
            if sig == prev_sig:
                repeat += 1
        prev_sig = norm_err(s["cmd"], s["rc"], s.get("tail", "")) if s["rc"] != 0 else None
    total_s = sum(s["seconds"] for s in steps)
    last = steps[-1]["ts"] if steps else "-"
    return dict(steps=len(steps), build_steps=build_n, total_s=round(total_s, 1),
                fails=fails, distinct_errors=len(sigs), repeat_errors=repeat,
                last_ts=last, top_errors=sigs.most_common(3))

print(f"{'lang':6} {'steps':>5} {'fails':>5} {'distinct':>8} {'repeat':>6} {'total_s':>8}  last")
for lang in ("go", "rust", "blood"):
    d = load(lang)
    if d is None:
        print(f"{lang:6} {'-':>5}  (no log)")
        continue
    print(f"{lang:6} {d['steps']:>5} {d['fails']:>5} {d['distinct_errors']:>8} "
          f"{d['repeat_errors']:>6} {d['total_s']:>8}  {d['last_ts']}")
    for sig, n in d["top_errors"]:
        print(f"        x{n}: {sig}")
