#!/usr/bin/env bash
# race-day-runner-v7.sh — RACE MODE for Blood 1BRC EC2 finals (protocol §8).
# v7 DEADMAN vs v6 (Josh's self-terminating-instance design): launch passes
# --instance-initiated-shutdown-behavior terminate, stage poweroff itself on
# exit (fail grace 420s / pass grace 1200s), systemd --runtime-maxsec=5700
# reaps a hung unit, and an instance-side deadman timer poweroffs at 100min
# no matter what. Instance polices itself: dead runner != stranded billing.
# CAPMIN raised 75 -> 100 to outlast the deadman window.
# v6 change vs v5: Debian 13 PINNED AMIs replace AL2023-SSM. Reason: bg218
# CLANG-GATE-FAIL — AL2023 ships clang 15, Blood v0.0.25 needs >=16. Debian 13
# (trixie) ships clang 19.1 from apt — same backend as the Pi dev fights.
# Also: default user admin (Debian), apt instead of dnf in userdata + stage.
# Everything else stays the PROVEN recipe (bg216 smoke-pass + bg218 push fix):
# JSON args via pushed script (bug 063), pubkey-in-userdata, on-demand,
# integrity gate, dry-run gate on the SAME script/args, direct-connect pushes
# (no nested ProxyCommand — bg217), teardown trap + verified teardown.
# Usage: race-day-runner-v7.sh race <g|i>
# RUNNER-V7-COMPLETE
set -euo pipefail

WS=/home/joist/.joist/workspace
BR=$WS/benchrig
EXP=$WS/videoscripts/blood-experiment
SRC=$EXP/race-day
PIT=$EXP/pi-tools
RUNDIR=$EXP/ec2
REGION=us-west-2
SG=sg-0f76830938de8e01b
SUBNET=subnet-0ab9ddfb4f63f4dc7
KNAME=benchrig-agent
KEY=$BR/keys/benchrig_ed25519
KH=$BR/known_hosts
ARG=${1:-}; ARCHSEL=${2:-}
[ "$ARG" = race ] && { [ "$ARCHSEL" = g ] || [ "$ARCHSEL" = i ]; } || { echo "usage: $0 race <g|i>" >&2; exit 2; }
# Pinned Debian 13 AMIs (owner 136693071363, verified via describe-images)
case $ARCHSEL in
  g) ITYPE=c7g.2xlarge;  ARCH=arm64;   AMI=ami-02a22041549fa0cba ;;
  i) ITYPE=c7i.2xlarge;  ARCH=x86_64;  AMI=ami-0d9401e6b10515a2a ;;
esac
CAPMIN=100

log(){ echo "[v7-$ARCHSEL] $*" >&2; }
die(){ echo "[v7-$ARCHSEL] FATAL: $*" >&2; exit 1; }
grep -q "RUNNER-V7-COMPLETE" "$0" || die "runner file truncated (integrity gate)"
mkdir -p "$RUNDIR/results"

tssh(){ ssh -F "$BR/ssh_config" thunk "$@" >&2; }
tscp(){ scp -F "$BR/ssh_config" "$@" >&2; }

# ---- keypair readiness (opportunistic; userdata injection is the real path) ----
PUBSRC=$RUNDIR/agent.pub
cp "$KEY.pub" "$PUBSRC"
tscp "$PUBSRC" thunk:/tmp/agent.pub
KPSTATE=$(ssh -F "$BR/ssh_config" thunk 'bash /tmp/kp-script.sh' 2>/dev/null || true)
log "keypair state: ${KPSTATE:-unknown}"

# ---- userdata: key injection + apt pkgs (Debian admin user) ------------------
PUBKEY=$(cat "$KEY.pub")
cat > "$RUNDIR/blood-ud-race.sh" <<EOS2
#!/usr/bin/env bash
exec >/var/log/blood-ud.log 2>&1
set -x
mkdir -p /home/admin/.ssh
grep -qF '$PUBKEY' /home/admin/.ssh/authorized_keys 2>/dev/null || printf '%s\n' '$PUBKEY' >> /home/admin/.ssh/authorized_keys
chmod 700 /home/admin/.ssh
chmod 600 /home/admin/.ssh/authorized_keys
chown -R admin:admin /home/admin/.ssh
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq time git tar gzip
echo "UD-DONE \$(date -u +%FT%TZ)" >> /var/log/blood-ud.log
EOS2
LUDSHA=$(sha256sum "$RUNDIR/blood-ud-race.sh" | cut -d' ' -f1)
tscp "$RUNDIR/blood-ud-race.sh" thunk:/tmp/blood-ud-race.sh
RUDSHA=$(ssh -F "$BR/ssh_config" thunk 'sha256sum /tmp/blood-ud-race.sh | cut -d" " -f1' 2>/dev/null)
[ "$LUDSHA" = "$RUDSHA" ] || die "userdata push corrupted"
log "userdata push verified"

# ---- source bundle: pi-tools + race-day sources, one tar via thunk ---------
tssh 'rm -rf /tmp/race-src && mkdir -p /tmp/race-src/pi-tools /tmp/race-day'
tscp "$PIT/gen_dataset.py" "$PIT/verify_reference.py" "$PIT/check_output.py" thunk:/tmp/race-src/pi-tools/
tscp "$SRC/main.go" "$SRC/main.rs" "$SRC/main.blood" "$SRC/package.blood" thunk:/tmp/race-day/
tssh 'cd /tmp && tar czf race-src.tgz race-src race-day && sha256sum race-src.tgz | cut -d" " -f1'
# relay bundle through THIS container (thunk cannot ssh the instance; instance
# only accepts the agent key). scp thunk -> local, then local -> instance.
tscp thunk:/tmp/race-src.tgz "$RUNDIR/results/race-src.tgz" || die "BUNDLE-RELAY-FAIL"
BSHA=$(sha256sum "$RUNDIR/results/race-src.tgz" | cut -d' ' -f1)
log "bundle sha local=$BSHA"
SRCBUNDLE="$RUNDIR/results/race-src.tgz"

log "AMI=$AMI (Debian 13 pinned) ITYPE=$ITYPE"

# ---- launch script (one shell on thunk, JSON verbatim — bug 063 rule) ------
cat > "$RUNDIR/launch-race-v7.sh" <<EOS
#!/usr/bin/env bash
set -euo pipefail
REGION=$REGION
SG=$SG
SUBNET=$SUBNET
ITYPE=$ITYPE
KNAME=$KNAME
DRYRUN=\${1:-}
DRYARG=""
[ "\$DRYRUN" = dry ] && DRYARG="--dry-run"
IID=\$(aws ec2 run-instances --region \$REGION \\
  --image-id $AMI \\
  --instance-type \$ITYPE \\
  --subnet-id \$SUBNET \\
  --security-group-ids \$SG \\
  --user-data fileb:///tmp/blood-ud-race.sh \\
  --block-device-mappings '[{"DeviceName":"/dev/xvda","Ebs":{"VolumeSize":30,"VolumeType":"gp3"}}]' \\
  --instance-initiated-shutdown-behavior terminate \\
  --tag-specifications 'ResourceType=instance,Tags=[{Key=proj,Value=blood1brc},{Key=kind,Value=race},{Key=arch,Value=$ARCHSEL}]' \\
  \$DRYARG --query 'Instances[0].InstanceId' --output text)
echo "\$IID"
EOS
tscp "$RUNDIR/launch-race-v7.sh" thunk:/tmp/launch-race-v7.sh

# ---- dry-run gate on the SAME script/args ----------------------------------
DRYOUT=$(ssh -F "$BR/ssh_config" thunk 'bash /tmp/launch-race-v7.sh dry' 2>&1 || true)
if echo "$DRYOUT" | grep -q "DryRunOperation\|would have succeeded"; then
  log "DRYRUN-GATE-PASS"
else
  die "dry-run gate failed: $DRYOUT"
fi

# ---- launch ----------------------------------------------------------------
IID=$(ssh -F "$BR/ssh_config" thunk 'bash /tmp/launch-race-v7.sh' 2>/dev/null | tail -1)
case "$IID" in i-*) ;; *) die "launch failed: $IID";; esac
log "LAUNCHED $IID ($ITYPE) — teardown armed"
trap 'ssh -F "$BR/ssh_config" thunk "aws ec2 terminate-instances --instance-ids $IID >/dev/null 2>&1" || true; echo "[v7-$ARCHSEL] TRAP: terminated $IID" >&2' EXIT

# ---- IP --------------------------------------------------------------------
IP=""
for i in $(seq 1 12); do
  IP=$(ssh -F "$BR/ssh_config" thunk "aws ec2 describe-instances --instance-ids $IID --query 'Reservations[].Instances[0].PublicIpAddress' --output text" 2>/dev/null | tail -1)
  [ -n "$IP" ] && [ "$IP" != "None" ] && break
  sleep 5
done
[ -n "$IP" ] && [ "$IP" != "None" ] || die "no IP in 60s"
log "IP=$IP"

# ---- ssh wait (Debian default user: admin) ----------------------------------
SSHO=(-i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no
      -o UserKnownHostsFile="$KH" -o ConnectTimeout=10)
UP=""
for i in $(seq 1 24); do
  if ssh "${SSHO[@]}" "admin@$IP" 'echo UP' >/dev/null 2>&1; then UP=1; break; fi
  sleep 10
done
[ -n "$UP" ] || die "ssh never connected in 240s"
log "SSH-OK"

# ---- push sources + stage script, launch under nohup -----------------------
# direct container->instance (SG port 22 open; SSHO-verified connect above).
# bg217 rule: never reintroduce nested ProxyCommand constructs.
ISHO=("${SSHO[@]}")
scp "${ISHO[@]}" "$SRCBUNDLE" "admin@$IP:/tmp/race-src.tgz" || die "SRC-PUSH-FAIL"
scp "${ISHO[@]}" "$RUNDIR/stage-race-v7.sh" "admin@$IP:/bench/stage-race-v7.sh" 2>/dev/null \
  || { ssh "${ISHO[@]}" "admin@$IP" 'sudo mkdir -p /bench && sudo chown admin /bench'
       scp "${ISHO[@]}" "$RUNDIR/stage-race-v7.sh" "admin@$IP:/bench/stage-race-v7.sh"; } \
  || die "STAGE-PUSH-FAIL"
# Bug 065 fix: launch via systemd-run on the instance (nohup is killed by
# Debian session-scope cleanup when ssh disconnects). The launcher script is
# pushed as a file (bug 063 rule: no complex content through the ssh layer).
scp "${ISHO[@]}" "$RUNDIR/stage-launch-v7.sh" "admin@$IP:/bench/stage-launch-v7.sh" || die "LAUNCHER-PUSH-FAIL"
ssh "${ISHO[@]}" "admin@$IP" 'bash /bench/stage-launch-v7.sh' || die "STAGE-LAUNCH-FAIL"
log "STAGE-RUNNING (cap ${CAPMIN}m)"

# ---- poll for completion markers (tolerant of ssh blips) -------------------
DONE=""
DEAD=0
for i in $(seq 1 "$CAPMIN"); do
  sleep 60
  TAIL=$(ssh "${ISHO[@]}" "admin@$IP" 'tail -c 400 /bench/race-stage.log 2>/dev/null' 2>/dev/null || echo "")
  case "$TAIL" in
    *RUN-ARCH-DONE*) DONE=1; break;;
    *RUN-ARCH-FAIL*) die "STAGE-FAILED on instance — tail: $TAIL";;
  esac
  # bug-065 follow-up liveness probe: a dead unit must fail the runner in
  # minutes, not burn the cap as a zombie poll (bg220 burned ~$0.48 that way).
  # Two consecutive not-active probes = stage died without writing a marker.
  # Bug 068: the DEAD=0 reset must NOT run on non-probe iterations — the
  # original else-branch made "2 consecutive dead probes" unreachable.
  if [ $((i % 3)) = 0 ]; then
    USTATE=$(ssh "${ISHO[@]}" "admin@$IP" 'systemctl is-active bloodrace.service' 2>/dev/null || echo probe-lost)
    if [ "$USTATE" = "active" ]; then DEAD=0; else DEAD=$((DEAD+1)); fi
    if [ "$DEAD" -ge 2 ]; then die "STAGE-DIED (unit state=$USTATE, no completion marker) — tail: $TAIL"; fi
  fi
  if [ $((i % 10)) = 0 ]; then log "poll $i: $TAIL"; fi
done
[ -n "$DONE" ] || die "stage timeout ${CAPMIN}m"
log "RUN-ARCH-DONE received"

# ---- pull artifacts --------------------------------------------------------
mkdir -p "$RUNDIR/results"
scp "${ISHO[@]}" "admin@$IP:/bench/bench-summary.json" "$RUNDIR/results/bench-summary-$ARCHSEL.json" || die "PULL-FAIL summary"
scp "${ISHO[@]}" "admin@$IP:/bench/race-stage.log" "$RUNDIR/results/race-stage-$ARCHSEL.log" || true
scp "${ISHO[@]}" "admin@$IP:/bench/tool-versions.txt" "$RUNDIR/results/tool-versions-$ARCHSEL.txt" || true
ssh "${ISHO[@]}" "admin@$IP" 'cd /bench && tar czf bins.tgz gwork/go-1brc rwork/rust-1brc bwork/1brc out-go.txt out-rust.txt out-blood.txt' || true
scp "${ISHO[@]}" "admin@$IP:/bench/bins.tgz" "$RUNDIR/results/bins-$ARCHSEL.tgz" || true
log "ARTIFACTS-PULLED"

# ---- verified teardown + clear trap ----------------------------------------
ssh -F "$BR/ssh_config" thunk "aws ec2 terminate-instances --instance-ids $IID --output text" >/dev/null 2>&1 || true
sleep 8
STATE=$(ssh -F "$BR/ssh_config" thunk "aws ec2 describe-instances --instance-ids $IID --query 'Reservations[].Instances[0].State.Name' --output text" 2>/dev/null | tail -1 || echo unknown)
log "teardown state: $STATE"
trap - EXIT
log "RACE-ARCH-DONE arch=$ARCHSEL iid=$IID"
exit 0
