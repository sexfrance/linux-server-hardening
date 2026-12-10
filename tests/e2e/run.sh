#!/usr/bin/env bash
# End-to-end test of the lockout-safety design, in a throwaway privileged
# container with systemd as PID 1 that looks like a KVM VM to velo-harden.
# Needs Docker. Usage:
#
#   bash tests/e2e/run.sh debian:12
#   bash tests/e2e/run.sh ubuntu:24.04
#   bash tests/e2e/run.sh rockylinux/rockylinux:9
#
# Steps, all over real SSH sessions:
#   1. full run: sudo user, keys only, SSH moved to 2222 after a real second
#      login, firewall, fail2ban, automatic updates   -> check "hardened"
#   2. --undo --yes                                    -> check "restored"
#   3. keys-only change, answer "no" at the login check -> check "unchanged"
#   4. keys-only change, connection dropped              -> check "unchanged"
#   5. keys-only change, velo-harden killed with SIGKILL; the safety-net
#      timer is fired early instead of waiting 5 minutes -> check "unchanged"

set -euo pipefail

BASE=${1:-debian:12}
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
tag="velo-harden-e2e:$(printf '%s' "$BASE" | tr '/:' '--')"
name="velo-harden-e2e-$$"

export MSYS_NO_PATHCONV=1
# Docker Desktop under Git Bash wants Windows-style paths.
repo_mount=$repo
here_build=$here
if command -v cygpath >/dev/null 2>&1; then
  repo_mount=$(cygpath -m "$repo")
  here_build=$(cygpath -m "$here")
fi

step() { printf '\n### %s\n' "$*"; }
x() { docker exec "$name" "$@"; }
# expect needs an open stdin to drive its pseudo-terminals.
xe() { docker exec -i "$name" expect "$@" </dev/null; }

step "Build the test image from $BASE"
docker build -q -t "$tag" --build-arg BASE="$BASE" "$here_build" >/dev/null

step "Start it with systemd"
docker run -d --name "$name" --privileged --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock \
  -v "$repo_mount:/src:ro" "$tag" >/dev/null
trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
for _ in $(seq 1 60); do
  state=$(x systemctl is-system-running 2>/dev/null || true)
  case $state in running|degraded) break ;; esac
  sleep 1
done
echo "systemd: $state"
# Docker leaves this marker; without it velo-harden treats the box as a VM.
x rm -f /.dockerenv
x bash /src/tests/e2e/setup.sh

# firewalld needs nftables features that some kernels lack (Docker Desktop's
# WSL2 kernel, for one). velo-harden handles that by leaving firewalld off and
# saying so; here we only want to know up front, so the firewall part of the
# test is skipped on such a kernel instead of failing the whole run.
fw=""
if x sh -c 'command -v dnf' >/dev/null 2>&1; then
  # systemctl start can return before firewalld gives up, so ask it afterwards.
  x sh -c 'dnf -q -y install firewalld >/dev/null 2>&1; systemctl start firewalld' >/dev/null 2>&1 || true
  sleep 5
  if [ "$(x firewall-cmd --state 2>/dev/null)" = "running" ]; then
    echo "firewalld works on this kernel"
  else
    echo "note: firewalld cannot start on this kernel; the firewall step is skipped in this run"
    fw=nofw
  fi
  x systemctl disable --now firewalld >/dev/null 2>&1 || true
fi

step "1. Full interactive run"
xe /src/tests/e2e/flow.exp full $fw
x bash /src/tests/e2e/check.sh hardened $fw

step "2. Undo"
x bash /src/velo-harden.sh --undo --yes --no-color
x bash /src/tests/e2e/check.sh restored $fw

step "3. Answer no at the login check"
xe /src/tests/e2e/flow.exp decline
x bash /src/tests/e2e/check.sh unchanged

step "4. Connection drops at the login check"
xe /src/tests/e2e/flow.exp hangup
x bash /src/tests/e2e/check.sh unchanged

step "5. velo-harden is killed at the login check"
xe /src/tests/e2e/flow.exp kill
x systemctl is-active --quiet velo-harden-safety-net.timer \
  || { echo "E2E FAIL: the safety-net timer is not armed after a kill" >&2; exit 1; }
echo "e2e ok: the safety-net timer is armed"
# Fire it now instead of waiting for it.
x systemctl start velo-harden-safety-net.service
x bash /src/tests/e2e/check.sh unchanged

printf '\nAll end-to-end tests passed on %s.\n' "$BASE"
