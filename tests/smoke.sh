#!/usr/bin/env bash
# Smoke test for velo-harden. Run it as root inside a throwaway container,
# never on a real server:
#
#   docker run --rm -v "$PWD:/src:ro" debian:12 bash /src/tests/smoke.sh
#
# It checks that:
#   1. --help, --version and bad options behave;
#   2. without a terminal and without --yes it refuses to run;
#   3. --dry-run changes nothing at all under /etc;
#   4. --yes runs every step without a problem;
#   5. a second --yes run is a no-op (idempotent);
#   6. --undo puts the backups back, and a second --undo has nothing to do.
#
# Application containers have no systemd, firewall or swap, so those steps
# take their "skipped" path here; the CI workflow also lints the script.

set -euo pipefail

SCRIPT=${SCRIPT:-/src/velo-harden.sh}
# A public key made for this test only. Its private half was thrown away.
KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE8gv2CkUbllbavJC8eyeI++Hn3uBbWFlrWu7Rr/G4PN velo-harden-ci"
TEST_USER=velotest
OUT=$(mktemp)

fail() { echo "FAIL: $*" >&2; echo "----- last output -----" >&2; tail -n 40 "$OUT" >&2; exit 1; }
pass() { echo "ok: $*"; }
step() { echo; echo "=== $*"; }

# Runs velo-harden, keeps its output in $OUT and returns its exit code.
vh() {
  local rc=0
  bash "$SCRIPT" --no-color "$@" >"$OUT" 2>&1 </dev/null || rc=$?
  cat "$OUT"
  return "$rc"
}

etc_snapshot() {
  find /etc -xdev \( -type f -o -type l \) -printf '%p %s %T@ %m\n' 2>/dev/null | sort | md5sum
}

[ "$(id -u)" -eq 0 ] || { echo "Run this as root in a throwaway container." >&2; exit 1; }
[ -f /.dockerenv ] || [ -f /run/.containerenv ] || [ "${VELO_HARDEN_TEST_ANYWAY:-}" = "1" ] || {
  echo "This test changes the system. Run it in a container (or set VELO_HARDEN_TEST_ANYWAY=1)." >&2
  exit 1
}

# shellcheck disable=SC1091
. /etc/os-release
echo "Testing velo-harden on ${PRETTY_NAME}"

step "Prepare: an SSH server, so the SSH step has something to read"
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update >/dev/null
  apt-get -qq install -y --no-install-recommends openssh-server findutils >/dev/null
else
  dnf -q -y install openssh-server findutils >/dev/null
fi
ssh-keygen -A >/dev/null
mkdir -p /run/sshd
pass "openssh-server installed"

step "1. --help, --version, unknown option"
vh --help >/dev/null || fail "--help should exit 0"
grep -q "Usage:" "$OUT" || fail "--help should print usage"
vh --version >/dev/null || fail "--version should exit 0"
grep -q "velo-harden " "$OUT" || fail "--version should print the version"
if vh --no-such-option >/dev/null; then fail "an unknown option should fail"; fi
if vh --only nosuchstep >/dev/null; then fail "an unknown step should fail"; fi
pass "options"

step "2. No terminal and no --yes: refuse"
if vh >/dev/null; then fail "running without a terminal and without --yes should refuse"; fi
grep -q -- "--yes" "$OUT" || fail "the refusal should mention --yes"
pass "refuses without a terminal"

step "3. --dry-run changes nothing"
before=$(etc_snapshot)
vh --dry-run --yes --user "$TEST_USER" --key "$KEY" || fail "--dry-run should exit 0"
grep -q "Dry run: nothing was changed" "$OUT" || fail "--dry-run should say nothing changed"
grep -q "would" "$OUT" || fail "--dry-run should show what it would do"
after=$(etc_snapshot)
[ "$before" = "$after" ] || fail "--dry-run changed files under /etc"
[ ! -e /var/lib/velo-harden ] || fail "--dry-run created /var/lib/velo-harden"
[ ! -e /var/log/velo-harden.log ] || fail "--dry-run created the log file"
id "$TEST_USER" >/dev/null 2>&1 && fail "--dry-run created a user"
pass "dry run left /etc untouched"

step "4. --yes applies the safe defaults"
vh --yes --user "$TEST_USER" --key "$KEY" || fail "--yes should exit 0 (exit code $?)"
grep -q "Needs a look" "$OUT" && fail "--yes reported a problem"
id "$TEST_USER" >/dev/null || fail "user $TEST_USER was not created"
home=$(getent passwd "$TEST_USER" | cut -d: -f6)
grep -qF "$KEY" "$home/.ssh/authorized_keys" || fail "the key was not installed"
[ "$(stat -c %a "$home/.ssh")" = "700" ] || fail "the .ssh folder should be mode 700"
[ "$(stat -c %a "$home/.ssh/authorized_keys")" = "600" ] || fail "authorized_keys should be mode 600"
[ "$(stat -c %U "$home/.ssh/authorized_keys")" = "$TEST_USER" ] || fail "authorized_keys should belong to $TEST_USER"
if command -v apt-get >/dev/null 2>&1; then
  grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades || fail "unattended-upgrades not switched on"
else
  grep -Eq '^apply_updates *= *yes' /etc/dnf/automatic.conf || fail "dnf-automatic not switched on"
fi
grep -q "velo-harden" /etc/ssh/sshd_config && fail "--yes must not change sshd_config without a key login to prove it is safe"
[ -s /var/lib/velo-harden/journal ] || fail "no journal was written"
[ -s /var/log/velo-harden.log ] || fail "no log was written"
pass "safe defaults applied"

step "5. A second --yes run changes nothing"
journal_before=$(md5sum </var/lib/velo-harden/journal)
etc_before=$(etc_snapshot)
vh --yes --user "$TEST_USER" --key "$KEY" || fail "second --yes run should exit 0"
# Package updates are installed on every run; nothing else may change again.
changed=$(awk '/^  Changed:/ { f = 1; next } /^  [A-Z]/ { f = 0 } f && /^    \+ /' "$OUT" | grep -v "latest package updates" || true)
[ -z "$changed" ] || fail "the second run changed something again: $changed"
[ "$journal_before" = "$(md5sum </var/lib/velo-harden/journal)" ] || fail "second run added journal entries"
[ "$etc_before" = "$(etc_snapshot)" ] || echo "note: /etc changed on the second run (package updates can do this)"
[ "$(grep -cF "$KEY" "$home/.ssh/authorized_keys")" = "1" ] || fail "the key was added twice"
pass "idempotent"

step "6. --undo puts it back"
vh --undo --dry-run || fail "--undo --dry-run should exit 0"
grep -q "Dry run" "$OUT" || fail "--undo --dry-run should say it is a dry run"
[ -s /var/lib/velo-harden/journal ] || fail "--undo --dry-run removed the journal"
vh --undo --yes || fail "--undo should exit 0"
[ ! -s /var/lib/velo-harden/journal ] || fail "the journal should be gone after --undo"
if command -v apt-get >/dev/null 2>&1; then
  [ ! -e /etc/apt/apt.conf.d/20auto-upgrades ] || ! grep -q "velo-harden" /etc/apt/apt.conf.d/20auto-upgrades \
    || fail "20auto-upgrades was not restored"
else
  if [ -e /etc/dnf/automatic.conf ]; then
    grep -q "velo-harden" /etc/dnf/automatic.conf && fail "automatic.conf was not restored"
  fi
fi
[ -z "$(find /etc -name '*.velo-harden.bak')" ] || fail "backups are left behind after --undo"
id "$TEST_USER" >/dev/null || fail "--undo must keep the user"
grep -qF "$KEY" "$home/.ssh/authorized_keys" || fail "--undo must keep SSH keys, so nobody is locked out"
vh --undo --yes || fail "a second --undo should exit 0"
grep -q "Nothing to undo" "$OUT" || fail "a second --undo should have nothing to do"
pass "undo"

rm -f "$OUT"
echo
echo "All smoke tests passed on ${PRETTY_NAME}."
