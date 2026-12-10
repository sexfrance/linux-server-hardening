#!/usr/bin/env bash
# Checks the state of the e2e container after a flow. Usage:
#   check.sh hardened   after the full flow
#   check.sh restored   after --undo
#   check.sh unchanged  after a declined, dropped or killed SSH change
# A second argument "nofw" skips the firewall checks (see run.sh).
set -uo pipefail

KEY=/root/.ssh/id_ed25519
SSHO=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)

fail() { echo "E2E FAIL ($1): $2" >&2; exit 1; }
ok() { echo "e2e ok: $*"; }
# Debian and Ubuntu remove /run/sshd whenever the ssh service stops (often,
# with ssh.socket), and sshd -T refuses to run without it.
sshd_t() {
  if [ -f /etc/debian_version ]; then mkdir -p /run/sshd; fi
  "$(command -v sshd || echo /usr/sbin/sshd)" -T 2>/dev/null
}
val() { sshd_t | awk -v k="$1" '$1 == k { print $2; exit }'; }
listening() { [ -n "$(ss -Htln "sport = :$1")" ]; }
key_login() { ssh -i "$KEY" "${SSHO[@]}" -o BatchMode=yes -p "$1" "$2@127.0.0.1" "${3:-true}"; }
offers_password() {
  local out
  out=$(ssh "${SSHO[@]}" -o BatchMode=yes -o PubkeyAuthentication=no -p "$1" root@127.0.0.1 true 2>&1)
  [[ $out == *password* ]]
}
wait_port() {
  for _ in $(seq 1 20); do listening "$1" && return 0; sleep 0.5; done
  return 1
}

state=$1
nofw=0
[ "${2:-}" = "nofw" ] && nofw=1
case $state in
  hardened)
    [ "$(val passwordauthentication)" = "no" ] || fail "$state" "password logins should be off"
    case $(val permitrootlogin) in
      prohibit-password|without-password) ;;
      *) fail "$state" "root should log in with a key only" ;;
    esac
    wait_port 2222 || fail "$state" "sshd should listen on 2222"
    listening 22 && fail "$state" "sshd should not listen on 22 any more"
    key_login 2222 alice || fail "$state" "alice cannot log in with the key on 2222"
    key_login 2222 alice "sudo -n true" || fail "$state" "alice cannot use sudo"
    key_login 2222 root || fail "$state" "root cannot log in with the key on 2222"
    offers_password 2222 && fail "$state" "the server still offers password logins"
    if command -v apt-get >/dev/null 2>&1; then
      if (( ! nofw )); then
        ufw status | grep -q "Status: active" || fail "$state" "ufw should be active"
        ufw status | grep -Eq '^2222/tcp +ALLOW' || fail "$state" "ufw should allow 2222/tcp"
      fi
      grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades || fail "$state" "unattended-upgrades is off"
    else
      if (( ! nofw )); then
        [ "$(firewall-cmd --state 2>/dev/null)" = "running" ] || fail "$state" "firewalld should run"
        firewall-cmd --list-ports | grep -qw 2222/tcp || fail "$state" "firewalld should allow 2222/tcp"
      fi
      systemctl is-enabled --quiet dnf-automatic.timer || systemctl is-enabled --quiet dnf5-automatic.timer \
        || fail "$state" "dnf-automatic timer is off"
    fi
    fail2ban-client status sshd >/dev/null 2>&1 || fail "$state" "fail2ban should protect sshd"
    [ -f /etc/ssh/sshd_config.velo-harden.bak ] || fail "$state" "sshd_config was not backed up"
    [ ! -d /var/lib/velo-harden/pending ] || fail "$state" "the safety net was not cleaned up"
    systemctl is-active --quiet velo-harden-safety-net.timer && fail "$state" "the safety-net timer is still armed"
    if (( nofw )); then
      ok "hardened: keys only, SSH on 2222, fail2ban, automatic updates (firewall skipped on this kernel)"
    else
      ok "hardened: keys only, SSH on 2222, firewall, fail2ban, automatic updates"
    fi
    ;;
  restored)
    wait_port 22 || fail "$state" "sshd should listen on 22 again"
    listening 2222 && fail "$state" "sshd should not listen on 2222 any more"
    [ "$(val passwordauthentication)" = "yes" ] || fail "$state" "password logins should be back"
    grep -q "velo-harden" /etc/ssh/sshd_config && fail "$state" "the managed block is still in sshd_config"
    if command -v ufw >/dev/null 2>&1; then
      ufw status | grep -q "Status: inactive" || fail "$state" "ufw should be off again"
    else
      systemctl is-active --quiet firewalld && fail "$state" "firewalld should be stopped again"
    fi
    if command -v apt-get >/dev/null 2>&1 && [ -e /etc/apt/apt.conf.d/20auto-upgrades ]; then
      fail "$state" "20auto-upgrades should be gone again: it did not exist before"
    fi
    systemctl is-active --quiet fail2ban && fail "$state" "fail2ban should be stopped again"
    systemctl is-enabled --quiet fail2ban && fail "$state" "fail2ban should be disabled again"
    [ -z "$(find /etc -name '*.velo-harden.bak')" ] || fail "$state" "backups are left behind"
    id alice >/dev/null 2>&1 || fail "$state" "undo must keep the user"
    key_login 22 root || fail "$state" "root cannot log in with the key on 22"
    key_login 22 alice || fail "$state" "alice cannot log in with the key on 22"
    ok "restored: port 22, passwords on, firewall and fail2ban off, user and keys kept"
    ;;
  unchanged)
    wait_port 22 || fail "$state" "sshd should listen on 22"
    [ "$(val passwordauthentication)" = "yes" ] || fail "$state" "password logins should still be on"
    grep -q "^PasswordAuthentication no" /etc/ssh/sshd_config && fail "$state" "sshd_config still turns passwords off"
    offers_password 22 || fail "$state" "the server should still offer password logins"
    [ ! -f /var/lib/velo-harden/pending/revert.sh ] || fail "$state" "the safety net is still pending"
    systemctl is-active --quiet velo-harden-safety-net.timer && fail "$state" "the safety-net timer is still armed"
    key_login 22 root || fail "$state" "root cannot log in with the key"
    ok "unchanged: the previous SSH settings are back"
    ;;
  *) echo "usage: check.sh hardened|restored|unchanged" >&2; exit 2 ;;
esac
