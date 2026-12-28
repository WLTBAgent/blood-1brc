#!/usr/bin/env bash
# stage-race-v7.sh — runs ON the EC2 race instance (protocol §8), Debian 13.
# v7 deadman vs v6: the stage now TERMINATES ITS OWN INSTANCE on exit.
# Josh's design (2026-12-28): instance polices itself so a dead runner or
# dead network can never strand a billing instance again.
#   - EXIT trap prints STAGE-EXIT (rc + line), sleeps a grace window, then
#     `sudo systemctl poweroff`. Launch passes
#     --instance-initiated-shutdown-behavior terminate, so poweroff = the
#     instance is TERMINATED, never parked in stopped-state billing.
#   - PASS grace = 1200s (runner pulls artifacts then kills early).
#     fail() shortens grace to 420s (runner grabs the log tail; if the
#     runner is dead the box still dies 7 min later, ~$0.08 worst case).
#   - systemd-run --runtime-maxsec=5700 caps a hung stage: systemd kills
#     the unit at 95m, EXIT trap fires, instance still terminates itself.
# v6 change vs v5: apt replaces dnf; clang 19 comes from Debian trixie repos
# (Blood v0.0.25 needs >=16; AL2023's clang 15 failed the bg218 gate).
# Debian user is `admin` with passwordless sudo. Sequence: toolchain staging
# (pinned, Pi parity) -> 1M verify tier -> build all three R2 sources ->
# generate 1B dataset -> prefix sha gate vs the Pi dataset -> 2 warmups +
# 3 cold timed runs per binary, CHECK-PASS gate every run -> bench-summary.
set -eu
# Bug 067: systemd-run transient units inherit NO user environment. The stage
# referenced $HOME (rustup paths) and died on `set -u` at line 49 (bg222).
export HOME=/home/admin
# Root's PATH is minimal. rustup self-installs fine with the defaults.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -o pipefail
DEADMAN_GRACE=1200
trap 'rc=$?; [ $rc -ne 0 ] && DEADMAN_GRACE=420; echo "STAGE-EXIT line=$LINENO rc=$rc grace=${DEADMAN_GRACE}s"; sleep "$DEADMAN_GRACE"; sudo systemctl poweroff --no-wall || true' EXIT
# Bug 070: bare `go` in the tool-versions block died rc=127 before the build
# phase ever exported PATH (bg220 and bg226 both died here). Absolute paths.
# Grace policy: rc=0 keeps 1200s (artifact pull); ANY nonzero rc drops to 420s.
# systemd --runtime-maxsec kills with SIGTERM; route it through exit so the
# EXIT trap (and therefore the self-termination) fires on the hung-stage path.
trap 'exit 124' TERM
mkdir -p /bench
exec >> /bench/race-stage.log 2>&1
STEP(){ echo "PHASE $* $(date -u +%FT%TZ)"; }
fail(){ echo "RUN-ARCH-FAIL: $*"; exit 1; }

STEP env
ARCH=$(uname -m); NPROC=$(nproc)
echo "arch=$ARCH nproc=$NPROC"
lscpu | grep -E 'Model name|CPU\(s\)|MHz' | head -4 || true
free -m | head -2
df -h /bench / | head -4

STEP apt
sudo apt-get update -qq || true
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq time git tar gzip clang gcc python3 >/dev/null 2>&1 || \
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y time git tar gzip clang gcc python3
CLANGMAJ=$(clang --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+' | head -1 | cut -d. -f1 || echo 0)
echo "clang major: ${CLANGMAJ:-none}"
[ -n "$CLANGMAJ" ] && [ "$CLANGMAJ" -ge 16 ] || fail "CLANG-GATE-FAIL (need >=16, got ${CLANGMAJ:-none})"
echo "CLANG-GATE-PASS"

STEP toolchain-go
case $ARCH in
  aarch64) GOTGT=go1.27.5.linux-arm64.tar.gz ;;
  x86_64)  GOTGT=go1.27.5.linux-amd64.tar.gz ;;
  *) fail "unknown arch $ARCH" ;;
esac
cd /tmp
curl -sSfO "https://dl.google.com/go/$GOTGT"
curl -sSfO "https://dl.google.com/go/$GOTGT.sha256"
echo "$(cat $GOTGT.sha256)  $GOTGT" | sha256sum -c - || fail "GO-SHA-FAIL"
mkdir -p /bench/tools
rm -rf /bench/tools/go
tar -C /bench/tools -xzf $GOTGT
/bench/tools/go/bin/go version || fail "GO-RUN-FAIL"

STEP toolchain-rust
curl -sSf https://sh.rustup.rs -o rustup.sh
sh rustup.sh -y --profile minimal --default-toolchain 1.101.0 >/dev/null 2>&1 || fail "RUSTUP-FAIL"
$HOME/.cargo/bin/rustc --version || fail "RUSTC-RUN-FAIL"

STEP toolchain-blood
case $ARCH in
  aarch64) BLDTGT=blood-0.0.25-linux-arm64.tar.gz ;;
  x86_64)  BLDTGT=blood-0.0.25-linux-x86_64.tar.gz ;;
esac
RELURL="https://github.com/anomalyco/blood/releases/download/v0.0.25"
curl -sSfL -o "$BLDTGT" "$RELURL/$BLDTGT"
curl -sSfL -o SHA256SUMS.txt "$RELURL/SHA256SUMS.txt"
grep "$BLDTGT" SHA256SUMS.txt | sha256sum -c - || fail "BLOOD-SHA-FAIL"
rm -rf /bench/tools/blood
mkdir -p /bench/tools/blood
tar -C /bench/tools/blood -xzf "$BLDTGT"
rm -f "$BLDTGT" SHA256SUMS.txt
BLOOD=$(find /bench/tools/blood -type f -name blood | head -1)
[ -n "$BLOOD" ] || fail "BLOOD-BIN-NOT-FOUND"
chmod +x "$BLOOD"
"$BLOOD" --version || fail "BLOOD-RUN-FAIL"
{
  /bench/tools/go/bin/go version
  /home/admin/.cargo/bin/rustc --version
  "$BLOOD" --version
  clang --version | head -1
} > /bench/tool-versions.txt 2>&1
cat /bench/tool-versions.txt

STEP verify-1m
cd /bench
python3 tools-src/gen_dataset.py 1000000 /bench/m1m.txt /bench/gt-1m.txt
python3 tools-src/verify_reference.py /bench/m1m.txt /bench/gt-1m.txt | grep -q VERIFY-PASS || fail "VERIFY-1M-FAIL"
echo "VERIFY-1M-PASS"

STEP build
mkdir -p gwork rwork bwork/src
cp race-day/main.go gwork/
cp race-day/main.rs rwork/
cp race-day/main.blood bwork/src/
cp race-day/package.blood bwork/
export PATH=/bench/tools/go/bin:$HOME/.cargo/bin:$PATH
( cd gwork && go mod init app >/dev/null 2>&1 || true && /usr/bin/time -f "BUILD-TIME go %e" go build -o go-1brc . ) || fail "BUILD-GO-FAIL"
( cd rwork && /usr/bin/time -f "BUILD-TIME rust %e" rustc -O -C panic=abort -C target-cpu=native -o rust-1brc main.rs ) || fail "BUILD-RUST-FAIL"
( cd bwork && /usr/bin/time -f "BUILD-TIME blood-check %e" "$BLOOD" check src/main.blood && /usr/bin/time -f "BUILD-TIME blood-build %e" "$BLOOD" build -o 1brc ) || fail "BUILD-BLOOD-FAIL"
echo "BIN-SIZES"
ls -la gwork/go-1brc rwork/rust-1brc bwork/1brc
sha256sum gwork/go-1brc rwork/rust-1brc bwork/1brc
echo "BUILD-ALL-PASS"

STEP gen-1b
python3 tools-src/gen_dataset.py 1000000000 /bench/measurements-1b.txt /bench/gt-1b.txt
ls -la /bench/measurements-1b.txt
PFX=$(head -c 173591003 /bench/measurements-1b.txt | sha256sum | cut -d' ' -f1)
echo "prefix-sha=$PFX"
[ "$PFX" = "f881f1398fd4435da9b8f6b43777fc7a90ce8f6dbc3243a72c7f9564c1ecee21" ] || fail "PREFIX-SHA-FAIL (generator not deterministic across machines)"
echo "PREFIX-SHA-PASS"

STEP bench
BENCH(){ # lang bin
  local L=$1 B=$2
  for RUN in warm warm 1 2 3; do
    sync
    sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches'
    /usr/bin/time -v "$B" /bench/measurements-1b.txt > /bench/out-$L.txt 2> /bench/time-$L-$RUN.txt
    python3 tools-src/check_output.py /bench/gt-1b.txt /bench/out-$L.txt | grep -q CHECK-PASS || fail "CHECK-FAIL $L run=$RUN"
  done
  echo "BENCH-$L-PASS"
}
BENCH go   /bench/gwork/go-1brc
BENCH rust /bench/rwork/rust-1brc
BENCH blood /bench/bwork/1brc

STEP summarize
python3 - <<'PYEOF'
import json, re, subprocess, socket
def parse(l, r):
    t = open(f"/bench/time-{l}-{r}.txt").read()
    el = re.search(r"Elapsed \(wall clock\) time.*?: (\S+)", t).group(1)
    rss = re.search(r"Maximum resident set size \(kbytes\): (\d+)", t).group(1)
    parts = el.split(":")
    secs = sum(float(x) * 60 ** i for i, x in enumerate(reversed(parts)))
    return {"run": r, "elapsed_s": round(secs, 3), "max_rss_kb": int(rss)}
out = {"arch": subprocess.check_output(["uname","-m"]).decode().strip(),
       "host": socket.gethostname(),
       "cpu": next(l.split(":")[1].strip() for l in subprocess.check_output(["lscpu"]).decode().splitlines() if l.startswith("Model name")),
       "nproc": subprocess.check_output(["nproc"]).decode().strip(),
       "runs": {}}
# BUILD-TIME <label> <seconds> lines, scraped from race-stage.log
bt = {}
for line in open("/bench/race-stage.log"):
    m = re.match(r"BUILD-TIME (\S+) (\S+)", line)
    if m:
        bt[m.group(1)] = round(float(m.group(2)), 3)
out["build_times_s"] = bt
for l in ("go", "rust", "blood"):
    out["runs"][l] = [parse(l, r) for r in ("1", "2", "3")]
out["tools"] = [l.strip() for l in open("/bench/tool-versions.txt") if l.strip()]
json.dump(out, open("/bench/bench-summary.json","w"), indent=1)
print("SUMMARY-WRITTEN")
PYEOF
echo "RUN-ARCH-DONE"
