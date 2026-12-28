#!/usr/bin/env bash
# stage-launch-v7.sh — runs ON the instance. Extracts pushed sources and starts
# the stage under systemd-run so it survives ssh session teardown.
# Bug 065: Debian 13 systemd kills nohup'd children when the launching ssh
# session closes (session-N.scope cleanup). systemd-run transient units are
# immune. --collect cleans the unit up after exit.
# v7 deadman layers (Josh's self-terminating-instance design):
#   1. stage-race-v7 EXIT trap -> STAGE-EXIT marker -> poweroff (normal path)
#   2. --runtime-maxsec=5700: systemd reaps a hung stage at 95m (SIGTERM ->
#      stage TERM trap -> exit -> poweroff)
#   3. bloodrace-deadman timer armed HERE at 100min: fires poweroff
#      regardless of any trap — covers the SIGKILL class (wedged cgroup,
#      bash dies trap-less) and a dead runner. Success terminates the
#      instance long before 100m, so the timer only ever matters in failures.
#   Launch flags the instance --instance-initiated-shutdown-behavior
#   terminate, so every poweroff = TERMINATED, never stopped-state billing.
set -e
cd /bench
rm -rf tools-src race-day
tar xzf /tmp/race-src.tgz
mv race-src/pi-tools tools-src
# Bug 066: plain-user systemd-run hits polkit ("Interactive authentication
# required") on Debian 13. Run the transient unit via the account's
# passwordless sudo — root needs no polkit authorization.
# Bug 069: --runtime-maxsec is not a systemd-run option (invented in v7 build);
# the real interface is the unit property RuntimeMaxSec (systemd-run -p).
sudo systemd-run --unit=bloodrace --collect --property=RuntimeMaxSec=5700 --description="blood-1brc-race-stage" bash /bench/stage-race-v7.sh
sudo systemd-run --unit=bloodrace-deadman --on-active=6000 --collect --description="blood-race-deadman" systemctl poweroff --no-wall
echo "STAGE-STARTED-UNIT"
