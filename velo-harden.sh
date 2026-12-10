#!/usr/bin/env bash
# shellcheck shell=bash
#
# velo-harden: secure a fresh Linux VPS in a few minutes, without locking
# yourself out.
#
#   curl -sL https://velordp.cloud/harden.sh | bash
#
# Every step explains itself and asks before it changes anything. Every file
# it changes is backed up next to the original (for example
# /etc/ssh/sshd_config.velo-harden.bak) and --undo puts the backups back.
#
# Source and docs: https://github.com/sexfrance/linux-server-hardening
# License: MIT
# velo-harden by VeloRDP - fast VPS and containers in Amsterdam (velordp.cloud)
#
# The whole script is made of functions and only starts on its last line, so
# a download that stops halfway never runs half a script.

if [ -z "${BASH_VERSION:-}" ]; then
  echo "velo-harden needs bash. Run it like this: curl -sL https://velordp.cloud/harden.sh | bash" >&2
  exit 1
fi

set -u
set -o pipefail
umask 022

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
readonly VH_VERSION="1.0.0"
readonly VH_URL="https://velordp.cloud/harden.sh"
readonly VH_REPO="https://github.com/sexfrance/linux-server-hardening"
readonly VH_FOOTER="velo-harden by VeloRDP - fast VPS and containers in Amsterdam (velordp.cloud)"

readonly STATE_DIR="/var/lib/velo-harden"
readonly JOURNAL="$STATE_DIR/journal"
readonly PENDING_DIR="$STATE_DIR/pending"
readonly BAK=".velo-harden.bak"

readonly SSHD_CONFIG="/etc/ssh/sshd_config"
readonly SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
readonly BLOCK_BEGIN="# >>> velo-harden"
readonly BLOCK_END="# <<< velo-harden"
readonly SYSCTL_FILE="/etc/sysctl.d/90-velo-harden.conf"
readonly F2B_JAIL="/etc/fail2ban/jail.d/90-velo-harden.local"
readonly APT_AUTO_FILE="/etc/apt/apt.conf.d/20auto-upgrades"
readonly DNF_AUTO_FILE="/etc/dnf/automatic.conf"
readonly SWAPFILE="/swapfile"

# The SSH safety net: a change to the SSH settings undoes itself after
# SAFETY_SECONDS unless you confirm a new login first. The question waits
# CONFIRM_SECONDS, a little less, so the script normally reverts by itself.
readonly SAFETY_UNIT="velo-harden-safety-net"
readonly SAFETY_SECONDS=300
readonly CONFIRM_SECONDS=240

readonly ALL_STEPS="update autoupdates user ssh firewall fail2ban swap time sysctl"

LOG_FILE="/var/log/velo-harden.log"

# Options
ASSUME_YES=0
DRY_RUN=0
UNDO=0
USE_COLOR=1
OPT_ONLY=""
OPT_SKIP=""
OPT_USER=""
OPT_KEY=""
OPT_GITHUB=""
OPT_PORT=""

# Detected facts
OS_ID="" OS_VER="" OS_MAJOR="" OS_PRETTY="" OS_NAME=""
FAMILY="" PKG="" IS_FEDORA=0 IS_STREAM=0
VIRT="none" CONTAINER="" APP_CONTAINER=0 UNPRIV=0 SYSTEMD=0
SSHD_BIN="" SSH_UNIT="" SSHD_T=""
SSH_CLIENT_IP="" SSH_CLIENT_PORT="" SSH_SERVER_IP="" SSH_SERVER_PORT=""
SESSION_AUTH="" LOGIN_USER="root" KEY_USER=""
SUDO_GROUP="sudo"
declare -a SSHD_PORTS=() SSH_PORTS=()

# Run state
HAVE_TTY=0
APT_UPDATED=0
STEP_NO=0
STEP_TOTAL=0
REPLY_TEXT=""
NEW_PORT=""
PENDING_PORT=""
declare -a SUM_DONE=() SUM_OK=() SUM_SKIP=() SUM_FAIL=() SUM_NOTE=()

C_BOLD="" C_DIM="" C_BLUE="" C_GREEN="" C_YELLOW="" C_RED="" C_RESET=""

APT_OPTS=(-y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o DPkg::Lock::Timeout=600)

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
setup_colors() {
  if (( USE_COLOR )) && [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != "dumb" ]; then
    C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_BLUE=$'\e[34m' C_GREEN=$'\e[32m'
    C_YELLOW=$'\e[33m' C_RED=$'\e[31m' C_RESET=$'\e[0m'
  fi
}

say()  { printf '%s\n' "$*"; }
note() { printf '  %s\n' "$*"; }
ok()   { printf '  %s[ok]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
info() { printf '  %s...%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
warn() { printf '  %s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
die()  { printf '%s%s%s\n' "$C_RED" "$*" "$C_RESET" >&2; exit 1; }

# A block of explanation, already wrapped by hand.
explain() {
  local line
  while IFS= read -r line; do printf '  %s\n' "$line"; done <<<"$1"
}

step_header() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n%s%s[%d/%d] %s%s\n' "$C_BOLD" "$C_BLUE" "$STEP_NO" "$STEP_TOTAL" "$1" "$C_RESET"
}

# Summary lists. done_ = changed now, already = was fine, skipped = left as is,
# problem = needs a look, later = good to know.
done_() {
  SUM_DONE+=("$1")
  if (( DRY_RUN )); then
    printf '  %s[would do]%s %s\n' "$C_GREEN" "$C_RESET" "$1"
  else
    printf '  %s[done]%s %s\n' "$C_GREEN" "$C_RESET" "$1"
  fi
}
already() { SUM_OK+=("$1"); ok "$1"; }
skipped() { SUM_SKIP+=("$1"); printf '  %s[skipped]%s %s\n' "$C_DIM" "$C_RESET" "$1"; }
problem() { SUM_FAIL+=("$1"); printf '  %s[problem]%s %s\n' "$C_RED" "$C_RESET" "$1"; }
later()   { SUM_NOTE+=("$1"); }

log() {
  (( DRY_RUN )) && return 0
  printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

# Show the end of the log after a command failed.
log_tail() {
  (( DRY_RUN )) && return 0
  [ -r "$LOG_FILE" ] || return 0
  printf '  Last lines of %s:\n' "$LOG_FILE"
  tail -n 12 "$LOG_FILE" | sed 's/^/      /'
}

# ---------------------------------------------------------------------------
# Questions (always read from the terminal, so "curl | bash" works)
# ---------------------------------------------------------------------------
open_tty() {
  if [ -r /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
    exec 3</dev/tty
    HAVE_TTY=1
  fi
}

interactive() { (( ! ASSUME_YES )) && (( HAVE_TTY )); }

# ask_yn "Question?" Y|N -> 0 for yes, 1 for no.
ask_yn() {
  local q=$1 def=$2 ans hint="[Y/n]"
  if ! interactive; then
    if [ "$def" = "Y" ]; then note "$q yes (default)"; return 0; fi
    note "$q no (default)"
    return 1
  fi
  [ "$def" = "N" ] && hint="[y/N]"
  while true; do
    printf '  %s%s%s %s ' "$C_BOLD" "$q" "$C_RESET" "$hint"
    if ! read -r -u 3 ans; then printf '\n'; ans=""; fi
    case "${ans,,}" in
      "") [ "$def" = "Y" ]; return ;;
      y|yes) return 0 ;;
      n|no) return 1 ;;
      *) note "Please type y or n, or press Enter for the default." ;;
    esac
  done
}

# ask_text "Prompt:" -> REPLY_TEXT. Returns 1 when nobody can answer.
ask_text() {
  REPLY_TEXT=""
  interactive || return 1
  printf '  %s%s%s ' "$C_BOLD" "$1" "$C_RESET"
  if ! read -r -u 3 REPLY_TEXT; then printf '\n'; REPLY_TEXT=""; fi
  REPLY_TEXT=${REPLY_TEXT#"${REPLY_TEXT%%[![:space:]]*}"}
  REPLY_TEXT=${REPLY_TEXT%"${REPLY_TEXT##*[![:space:]]}"}
  return 0
}

# ---------------------------------------------------------------------------
# Changing things: every change goes through these helpers, so --dry-run is
# exact and every file is backed up before it is touched.
# ---------------------------------------------------------------------------
ensure_state_dir() {
  [ -d "$STATE_DIR" ] && return 0
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
}

# The journal lists every change in order; --undo walks it backwards.
# Fields are separated by tabs.
journal_add() {
  (( DRY_RUN )) && return 0
  ensure_state_dir || return 1
  local line
  line=$(printf '%s\t' "$@")
  line=${line%$'\t'}
  if [ -f "$JOURNAL" ] && grep -Fxq -- "$line" "$JOURNAL"; then return 0; fi
  printf '%s\n' "$line" >>"$JOURNAL"
}

# True when the journal has a line made of these fields, alone or followed
# by more fields.
journal_has_prefix() {
  [ -f "$JOURNAL" ] || return 1
  local prefix
  prefix=$(printf '%s\t' "$@")
  prefix=${prefix%$'\t'}
  awk -v p="$prefix" '$0 == p || index($0, p "\t") == 1 { found = 1 } END { exit !found }' "$JOURNAL"
}

journal_remove() {
  [ -f "$JOURNAL" ] || return 0
  local line tmp
  line=$(printf '%s\t' "$@")
  line=${line%$'\t'}
  tmp=$(grep -Fxv -- "$line" "$JOURNAL")
  if [ -n "$tmp" ]; then printf '%s\n' "$tmp" >"$JOURNAL"; else : >"$JOURNAL"; fi
}

# Run a command that changes the system. Output goes to the log.
do_cmd() {
  if (( DRY_RUN )); then
    printf '    %swould run:%s %s\n' "$C_DIM" "$C_RESET" "$*"
    return 0
  fi
  log "+ $*"
  "$@" >>"$LOG_FILE" 2>&1 </dev/null
}

# Keep a copy of a file before its first change: PATH.velo-harden.bak. Only
# the first original is kept, so running velo-harden again never overwrites it.
backup_file() {
  local p=$1
  (( DRY_RUN )) && return 0
  ensure_state_dir || return 1
  if journal_has_prefix backup "$p" || journal_has_prefix created "$p"; then return 0; fi
  if [ -e "$p" ]; then
    cp -a -- "$p" "$p$BAK" || return 1
    journal_add backup "$p"
  else
    journal_add created "$p"
  fi
}

shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

show_diff() {
  local p=$1 content=$2 old=/dev/null
  [ -f "$p" ] && old=$p
  if command -v diff >/dev/null 2>&1; then
    diff -u --label "$p (now)" --label "$p (after)" "$old" <(printf '%s\n' "$content") | sed 's/^/      /'
  else
    printf '      new content of %s:\n' "$p"
    printf '%s\n' "$content" | sed 's/^/      | /'
  fi
}

restorecon_quiet() {
  command -v restorecon >/dev/null 2>&1 && restorecon -R "$@" >/dev/null 2>&1
  return 0
}

# write_file PATH MODE CONTENT -> 0 changed (or would), 1 already the same, 2 failed.
# Existing files are rewritten in place, which keeps their owner, mode and
# SELinux label.
write_file() {
  local p=$1 mode=$2 content=$3
  if [ -f "$p" ] && [ "$(cat -- "$p")" = "$content" ]; then return 1; fi
  if (( DRY_RUN )); then
    show_diff "$p" "$content"
    return 0
  fi
  backup_file "$p" || return 2
  if [ -e "$p" ]; then
    printf '%s\n' "$content" >"$p" || return 2
  else
    mkdir -p -- "$(dirname -- "$p")" || return 2
    install -m "$mode" /dev/null "$p" || return 2
    printf '%s\n' "$content" >"$p" || return 2
    restorecon_quiet "$p"
  fi
  log "wrote $p"
  return 0
}

# ---------------------------------------------------------------------------
# Packages and services
# ---------------------------------------------------------------------------
pkg_installed() {
  local s
  case $PKG in
    apt)
      s=$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) || return 1
      [ "$s" = "install ok installed" ]
      ;;
    dnf) rpm -q --whatprovides "$1" >/dev/null 2>&1 ;;
  esac
}

apt_update() {
  (( APT_UPDATED )) && return 0
  do_cmd apt-get -q -o DPkg::Lock::Timeout=600 update || return 1
  APT_UPDATED=1
}

# pkg_install NAME... -> 0 when all are installed.
pkg_install() {
  local -a need=()
  local p
  for p in "$@"; do pkg_installed "$p" || need+=("$p"); done
  (( ${#need[@]} )) || return 0
  if (( DRY_RUN )); then
    printf '    %swould install:%s %s\n' "$C_DIM" "$C_RESET" "${need[*]}"
    return 0
  fi
  info "Installing ${need[*]}"
  case $PKG in
    apt) apt_update && do_cmd apt-get "${APT_OPTS[@]}" install --no-install-recommends "${need[@]}" ;;
    dnf) do_cmd dnf -y install "${need[@]}" ;;
  esac || { log_tail; return 1; }
  for p in "${need[@]}"; do journal_add pkg "$p"; done
}

have() { command -v "$1" >/dev/null 2>&1; }

svc_exists() {
  have systemctl || return 1
  local out
  out=$(systemctl list-unit-files --no-legend "$1" 2>/dev/null)
  [ -n "$out" ]
}

svc_active() { (( SYSTEMD )) && systemctl is-active --quiet "$1" 2>/dev/null; }

# Remember how a unit was before we touch it, so --undo can put it back.
svc_remember() {
  local unit=$1 en act
  journal_has_prefix svc "$unit" && return 0
  en=$(systemctl is-enabled "$unit" 2>/dev/null) || true
  act=$(systemctl is-active "$unit" 2>/dev/null) || true
  journal_add svc "$unit" "${en:-unknown}" "${act:-unknown}"
}

# Enable a unit (and start it when systemd runs).
svc_enable() {
  local unit=$1
  if ! have systemctl; then
    later "Could not turn on $unit because systemctl is missing."
    return 1
  fi
  (( DRY_RUN )) || svc_remember "$unit"
  if (( SYSTEMD )); then
    do_cmd systemctl enable --now "$unit"
  else
    do_cmd systemctl enable "$unit"
  fi
}

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------
detect_os() {
  [ -r /etc/os-release ] || die "Cannot read /etc/os-release, so velo-harden cannot tell which Linux this is."
  eval "$(
    # shellcheck disable=SC1091
    . /etc/os-release
    printf 'OS_ID=%q OS_VER=%q OS_PRETTY=%q OS_NAME=%q\n' "${ID:-}" "${VERSION_ID:-}" "${PRETTY_NAME:-}" "${NAME:-}"
  )"
  OS_MAJOR=${OS_VER%%.*}
  local supported=0 n
  case $OS_ID in
    debian)
      FAMILY=debian
      case $OS_MAJOR in 11|12|13) supported=1 ;; esac
      ;;
    ubuntu)
      FAMILY=debian
      if [[ $OS_VER =~ ^[0-9]+\.[0-9]+$ ]]; then
        n=$((10#${OS_VER/./}))
        (( n >= 2204 && n <= 2604 )) && supported=1
      fi
      ;;
    almalinux|rocky|centos)
      FAMILY=rhel
      if [ "$OS_ID" = "centos" ]; then
        [[ $OS_NAME == *Stream* ]] && IS_STREAM=1
        (( IS_STREAM )) || OS_MAJOR="unsupported"
      fi
      case $OS_MAJOR in 9|10) supported=1 ;; esac
      ;;
    fedora)
      FAMILY=rhel
      IS_FEDORA=1
      case $OS_MAJOR in 43|44) supported=1 ;; esac
      ;;
  esac
  if (( ! supported )); then
    die "velo-harden does not support ${OS_PRETTY:-this system} yet. It runs on Debian 11-13, Ubuntu 22.04-26.04, AlmaLinux, Rocky Linux and CentOS Stream 9-10, and Fedora 43-44. Nothing was changed."
  fi
  if [ "$FAMILY" = "debian" ]; then
    PKG=apt
    SUDO_GROUP=sudo
  else
    PKG=dnf
    SUDO_GROUP=wheel
  fi
}

detect_virt() {
  local c="" v="" envs
  # Docker and Podman first: on a WSL2 kernel (Docker Desktop) systemd reports
  # "wsl" for every container, before it looks at these files.
  if [ -f /.dockerenv ]; then c=docker
  elif [ -f /run/.containerenv ]; then c=podman
  elif have systemd-detect-virt; then
    c=$(systemd-detect-virt -c 2>/dev/null) || c=""
    v=$(systemd-detect-virt 2>/dev/null) || v=""
  fi
  [ "$c" = "none" ] && c=""
  if [ -z "$c" ]; then
    envs=$(tr '\0' '\n' </proc/1/environ 2>/dev/null) || envs=""
    if grep -qx 'container=lxc' <<<"$envs"; then c=lxc
    elif grep -q '^container=' <<<"$envs"; then c=$(sed -n 's/^container=//p' <<<"$envs" | head -n1)
    elif [ -d /proc/vz ] && [ ! -d /proc/bc ]; then c=openvz
    fi
  fi
  CONTAINER=$c
  if [ -n "$c" ]; then
    VIRT=$c
    case $c in
      docker|podman|oci|rkt) APP_CONTAINER=1 ;;
    esac
  else
    VIRT=${v:-none}
  fi
  if [ -r /proc/self/uid_map ] && ! awk '$1 == 0 && $2 == 0 && $3 == 4294967295 { full = 1 } END { exit !full }' /proc/self/uid_map; then
    UNPRIV=1
  fi
  [ -d /run/systemd/system ] && SYSTEMD=1
  return 0
}

in_container() { [ -n "$CONTAINER" ]; }

virt_label() {
  case $VIRT in
    none) printf 'no virtualization detected' ;;
    kvm|qemu) printf 'KVM virtual machine' ;;
    lxc|lxc-libvirt)
      if (( UNPRIV )); then printf 'LXC container (unprivileged)'; else printf 'LXC container'; fi ;;
    docker) printf 'Docker container' ;;
    podman) printf 'Podman container' ;;
    oci) printf 'OCI container' ;;
    openvz) printf 'OpenVZ container' ;;
    *) printf '%s' "$VIRT" ;;
  esac
}

# The SSH connection this script runs in. sudo drops SSH_CONNECTION, so look
# in the parent processes too.
find_ssh_connection() {
  local conn=${SSH_CONNECTION:-} pid=$$ i
  if [ -z "$conn" ]; then
    for ((i = 0; i < 20; i++)); do
      pid=$(awk '/^PPid:/ { print $2 }' "/proc/$pid/status" 2>/dev/null) || break
      [ -n "$pid" ] && [ "$pid" -gt 1 ] || break
      conn=$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | awk 'index($0, "SSH_CONNECTION=") == 1 { print substr($0, 16); exit }')
      [ -n "$conn" ] && break
    done
  fi
  [ -n "$conn" ] || return 0
  read -r SSH_CLIENT_IP SSH_CLIENT_PORT SSH_SERVER_IP SSH_SERVER_PORT <<<"$conn"
}

# How this session logged in (publickey, password...), read from the sshd log.
find_session_auth() {
  [ -n "$SSH_CLIENT_IP" ] || return 0
  local needle=" for $LOGIN_USER from $SSH_CLIENT_IP port $SSH_CLIENT_PORT " text
  text=$(
    {
      if have journalctl; then
        journalctl -q --no-pager -o cat --since=-14d -t sshd -t sshd-session -t sshd-auth 2>/dev/null
      fi
      cat /var/log/auth.log /var/log/secure 2>/dev/null
    } | grep -F -- "$needle" | grep -F 'Accepted '
  )
  [ -n "$text" ] || return 0
  SESSION_AUTH=$(tail -n 1 <<<"$text" | sed -n 's/.*Accepted \([^ ]*\) for .*/\1/p')
}

ensure_privsep_dir() {
  # Debian and Ubuntu sshd refuses to check its config without /run/sshd. The
  # ssh service creates it when it starts and removes it when it stops (with
  # ssh.socket on Ubuntu the service is often stopped); create it the same
  # way if it is missing. It is volatile runtime state, not configuration, so
  # a dry run creates it too.
  if [ "$FAMILY" = "debian" ] && [ ! -d /run/sshd ]; then
    mkdir -m 0755 /run/sshd 2>/dev/null || true
  fi
}

refresh_sshd_t() {
  SSHD_T=""
  [ -n "$SSHD_BIN" ] || return 0
  ensure_privsep_dir
  SSHD_T=$("$SSHD_BIN" -T 2>/dev/null) || SSHD_T=""
}

# sshd's own configuration check.
sshd_test() {
  ensure_privsep_dir
  "$SSHD_BIN" -t
}

sshd_value() { awk -v k="$1" '$1 == k { print $2; exit }' <<<"$SSHD_T"; }

refresh_ssh_ports() {
  local -a ports=()
  refresh_sshd_t
  if [ -n "$SSHD_T" ]; then
    mapfile -t ports < <(awk '$1 == "port" { print $2 }' <<<"$SSHD_T")
  elif [ -f "$SSHD_CONFIG" ]; then
    mapfile -t ports < <(cat "$SSHD_CONFIG" "$SSHD_DROPIN_DIR"/*.conf 2>/dev/null | awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2 }')
  fi
  (( ${#ports[@]} )) || ports=(22)
  mapfile -t SSHD_PORTS < <(printf '%s\n' "${ports[@]}" | sort -un)
  [ -n "$SSH_SERVER_PORT" ] && ports+=("$SSH_SERVER_PORT")
  mapfile -t SSH_PORTS < <(printf '%s\n' "${ports[@]}" | sort -un)
}

detect_ssh() {
  LOGIN_USER=root
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then LOGIN_USER=$SUDO_USER; fi
  if have sshd; then SSHD_BIN=$(command -v sshd)
  elif [ -x /usr/sbin/sshd ]; then SSHD_BIN=/usr/sbin/sshd
  fi
  if svc_exists ssh.service; then SSH_UNIT=ssh
  elif svc_exists sshd.service; then SSH_UNIT=sshd
  elif [ "$FAMILY" = "debian" ]; then SSH_UNIT=ssh
  else SSH_UNIT=sshd
  fi
  find_ssh_connection
  find_session_auth
  ensure_privsep_dir
  refresh_ssh_ports
}

user_home() { getent passwd "$1" | cut -d: -f6; }

# Number of key lines in a user's authorized_keys.
key_count() {
  local home f
  home=$(user_home "$1")
  f="$home/.ssh/authorized_keys"
  if [ -n "$home" ] && [ -s "$f" ]; then
    grep -cE '^[[:space:]]*[^#[:space:]]' "$f" || true
  else
    echo 0
  fi
}

is_private_ip() {
  local ip=${1#::ffff:}
  case $ip in
    10.*|192.168.*|127.*|169.254.*) return 0 ;;
    172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    [fF][cCdD]*:*|[fF][eE]80:*|::1) return 0 ;;
  esac
  return 1
}

# The address people use to reach this server, when we can tell.
public_address() {
  local a=${SSH_SERVER_IP#::ffff:}
  if [ -n "$a" ] && ! is_private_ip "$a"; then printf '%s' "$a"; return 0; fi
  if [ -z "$a" ] && have ip; then
    a=$(ip -o -4 addr show scope global 2>/dev/null | awk '{ split($4, x, "/"); print x[1] }' | while read -r x; do
      is_private_ip "$x" || { printf '%s\n' "$x"; break; }
    done)
    [ -n "$a" ] && { printf '%s' "$a"; return 0; }
  fi
  return 1
}

behind_nat() { [ -n "$SSH_SERVER_IP" ] && is_private_ip "$SSH_SERVER_IP"; }

# ---------------------------------------------------------------------------
# Step 1: update packages
# ---------------------------------------------------------------------------
step_update() {
  step_header "Update installed packages"
  explain "Installs the latest fixes for the software already on this server.
Nothing is removed and your own settings files are kept. This usually takes
a minute or two, longer on a server that has not been updated for a while."
  if ! ask_yn "Update packages now?" Y; then
    skipped "Package updates (you chose to skip them)"
    return 0
  fi
  if (( DRY_RUN )) && [ "$PKG" = "apt" ]; then
    local n
    n=$(apt-get -s -o Debug::NoLocking=1 upgrade --with-new-pkgs 2>/dev/null | grep -c '^Inst ') || true
    note "Packages with an update waiting, by the last package list download: ${n:-0}"
  fi
  info "Updating packages, this can take a few minutes"
  case $PKG in
    apt)
      if ! apt_update || ! do_cmd apt-get "${APT_OPTS[@]}" upgrade --with-new-pkgs; then
        log_tail
        problem "Package update did not finish. Your server is unchanged apart from any packages that did update. Run 'apt-get upgrade' to see why."
        return 0
      fi
      ;;
    dnf)
      if ! do_cmd dnf -y upgrade --refresh; then
        log_tail
        problem "Package update did not finish. Run 'dnf upgrade' to see why."
        return 0
      fi
      ;;
  esac
  done_ "Installed the latest package updates"
}

# ---------------------------------------------------------------------------
# Step 2: automatic security updates
# ---------------------------------------------------------------------------
# ini_set SECTION KEY VALUE: set KEY in [SECTION] of the INI text on stdin.
ini_set() {
  awk -v s="$1" -v k="$2" -v v="$3" '
    BEGIN { insec = 0; done = 0; seen = 0 }
    /^[[:space:]]*\[.*\][[:space:]]*$/ {
      if (insec && !done) { print k " = " v; done = 1 }
      name = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", name)
      insec = (name == s); if (insec) seen = 1
      print; next
    }
    insec && $0 ~ ("^[[:space:]]*" k "[[:space:]]*=") {
      if (!done) { print k " = " v; done = 1 }
      next
    }
    { print }
    END {
      if (!done) {
        if (!seen) { print ""; print "[" s "]" }
        print k " = " v
      }
    }'
}

ini_get() {
  awk -v s="$1" -v k="$2" '
    /^[[:space:]]*\[.*\][[:space:]]*$/ { name = $0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", name); insec = (name == s); next }
    insec && $0 ~ ("^[[:space:]]*" k "[[:space:]]*=") { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }'
}

step_autoupdates() {
  step_header "Automatic security updates"
  if [ "$FAMILY" = "debian" ]; then autoupdates_apt; else autoupdates_dnf; fi
}

autoupdates_apt() {
  local content dump extra=""
  content='// Written by velo-harden: refresh the package lists and install
// security updates automatically every day. The server never restarts by itself.
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";'
  if pkg_installed unattended-upgrades; then
    dump=$(apt-config dump 2>/dev/null) || dump=""
    if grep -qx 'APT::Periodic::Unattended-Upgrade "1";' <<<"$dump" && grep -qx 'APT::Periodic::Update-Package-Lists "1";' <<<"$dump"; then
      already "Automatic security updates are already on (unattended-upgrades)"
      return 0
    fi
  fi
  [ "$OS_ID" = "debian" ] && extra="
On Debian it also installs the regular fixes of your stable release."
  explain "Security fixes get installed every day without you having to log in.
It uses unattended-upgrades, the standard tool for this. It never restarts
the server by itself; you choose when to reboot.${extra}"
  if ! ask_yn "Turn on automatic security updates?" Y; then
    skipped "Automatic security updates (you chose to skip them)"
    return 0
  fi
  # Back up first: installing the package can create this file itself, and
  # --undo must go back to how it was before, not to the package's version.
  backup_file "$APT_AUTO_FILE"
  if ! pkg_install unattended-upgrades; then
    problem "Could not install unattended-upgrades, so automatic updates are not on yet."
    return 0
  fi
  write_file "$APT_AUTO_FILE" 644 "$content"
  case $? in
    0|1) done_ "Automatic security updates on (unattended-upgrades, daily, no automatic restarts)" ;;
    *) problem "Could not write $APT_AUTO_FILE." ;;
  esac
}

dnf_auto_timer() {
  local t
  for t in dnf5-automatic.timer dnf-automatic.timer; do
    if svc_exists "$t"; then printf '%s' "$t"; return 0; fi
  done
  return 1
}

autoupdates_dnf() {
  local kind=security current new timer en
  (( IS_STREAM )) && kind=default
  if pkg_installed dnf-automatic || pkg_installed dnf5-plugin-automatic; then
    current=""
    [ -f "$DNF_AUTO_FILE" ] && current=$(cat "$DNF_AUTO_FILE")
    timer=$(dnf_auto_timer) || timer=""
    en=""
    [ -n "$timer" ] && en=$(systemctl is-enabled "$timer" 2>/dev/null)
    if [ "$en" = "enabled" ] && [ "$(ini_get commands apply_updates <<<"$current")" = "yes" ]; then
      already "Automatic updates are already on (dnf-automatic)"
      return 0
    fi
  fi
  if (( IS_STREAM )); then
    explain "CentOS Stream does not mark updates as security updates, so this installs
all updates automatically once a day."
  else
    explain "Security fixes get installed once a day without you having to log in.
It uses dnf-automatic, the standard tool for this. It never restarts the
server by itself; you choose when to reboot."
  fi
  if ! ask_yn "Turn on automatic security updates?" Y; then
    skipped "Automatic security updates (you chose to skip them)"
    return 0
  fi
  if ! pkg_install dnf-automatic; then
    if ! (( IS_FEDORA )) || ! pkg_install dnf5-plugin-automatic; then
      problem "Could not install dnf-automatic, so automatic updates are not on yet."
      return 0
    fi
  fi
  current=""
  [ -f "$DNF_AUTO_FILE" ] && current=$(cat "$DNF_AUTO_FILE")
  [ -n "$current" ] || current="# Written by velo-harden. Every other setting keeps its default."
  new=$(ini_set commands apply_updates yes <<<"$current" | ini_set commands upgrade_type "$kind")
  write_file "$DNF_AUTO_FILE" 644 "$new"
  if [ $? -eq 2 ]; then
    problem "Could not write $DNF_AUTO_FILE."
    return 0
  fi
  timer=$(dnf_auto_timer) || timer=""
  if [ -z "$timer" ]; then
    if (( DRY_RUN )); then timer=dnf-automatic.timer; else
      problem "dnf-automatic is installed but its timer was not found, so updates are not scheduled yet."
      return 0
    fi
  fi
  if ! svc_enable "$timer"; then
    problem "Could not turn on $timer."
    return 0
  fi
  done_ "Automatic updates on (dnf-automatic, ${kind} updates, daily, no automatic restarts)"
}

# ---------------------------------------------------------------------------
# Step 3: sudo user and SSH key
# ---------------------------------------------------------------------------
valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$1" != "root" ]; }

valid_key_line() {
  [[ $1 =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/]+={0,3}([[:space:]].*)?$ ]] || return 1
  if have ssh-keygen; then
    local tmp rc
    tmp=$(mktemp) || return 1
    printf '%s\n' "$1" >"$tmp"
    ssh-keygen -l -f "$tmp" >/dev/null 2>&1
    rc=$?
    rm -f "$tmp"
    return "$rc"
  fi
  return 0
}

# Print one fingerprint line per key.
key_fingerprints() {
  local keys=$1 tmp line
  if have ssh-keygen && tmp=$(mktemp); then
    printf '%s\n' "$keys" >"$tmp"
    ssh-keygen -l -f "$tmp" 2>/dev/null | sed 's/^/      /'
    rm -f "$tmp"
  else
    while IFS= read -r line; do
      printf '      %s ... %s\n' "${line%% *}" "$(awk '{ print $3 }' <<<"$line")"
    done <<<"$keys"
  fi
}

fetch_github_keys() {
  local name=$1 url
  url="https://github.com/$name.keys"
  if have curl; then curl -fsSL --max-time 20 "$url"
  elif have wget; then wget -qO- --timeout=20 "$url"
  else return 3
  fi
}

# Read keys from the person (paste or GitHub). Sets REPLY_TEXT to the keys.
prompt_for_keys() {
  local user=$1 count=$2 input keys tries=0 line bad
  if (( count > 0 )); then
    note "$user already has $count SSH key(s)."
  else
    explain "An SSH key logs you in without a password and cannot be guessed. You
need its public half: the one line in id_ed25519.pub (or id_rsa.pub) on your
computer. Create one with 'ssh-keygen -t ed25519' if you have none."
  fi
  while (( tries < 3 )); do
    tries=$((tries + 1))
    ask_text "Paste a public key, type a GitHub username to import its keys, or press Enter to skip:" || return 1
    input=$REPLY_TEXT
    [ -n "$input" ] || return 1
    if [[ $input == *"PRIVATE KEY"* || $input == "-----BEGIN"* ]]; then
      warn "That is a private key. Keep it on your computer and never paste it anywhere. Paste the .pub file instead."
      continue
    fi
    if valid_key_line "$input"; then
      REPLY_TEXT=$input
      return 0
    fi
    if [[ $input =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]]; then
      info "Fetching the public keys of GitHub user $input"
      if ! keys=$(fetch_github_keys "$input"); then
        warn "Could not fetch keys for GitHub user '$input'. Check the name, or paste a key instead."
        continue
      fi
      bad=""
      local -a good=()
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        if valid_key_line "$line"; then good+=("$line"); else bad=1; fi
      done <<<"$keys"
      if (( ${#good[@]} == 0 )); then
        warn "GitHub user '$input' has no public SSH keys. Add one at github.com/settings/keys, or paste a key instead."
        continue
      fi
      [ -n "$bad" ] && warn "Some lines from GitHub were not valid SSH keys and are left out."
      keys=$(printf '%s\n' "${good[@]}")
      note "Found ${#good[@]} key(s) on github.com/$input:"
      key_fingerprints "$keys"
      if ask_yn "Add these keys for $user?" Y; then
        REPLY_TEXT=$keys
        return 0
      fi
      continue
    fi
    warn "That does not look like a public key (it starts with ssh-ed25519, ssh-rsa or ecdsa-) or a GitHub username."
  done
  return 1
}

# install_keys USER KEYS -> adds the keys that are not there yet.
install_keys() {
  local user=$1 keys=$2 home grp dir file line blob added=0
  local -a add=()
  home=$(user_home "$user")
  if [ -z "$home" ] && (( DRY_RUN )); then home="/home/$user"; fi
  [ -n "$home" ] || { problem "Could not find the home folder of $user."; return 1; }
  dir="$home/.ssh"
  file="$dir/authorized_keys"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    blob=$(awk '{ for (i = 1; i < NF; i++) if ($i ~ /^(ssh-|ecdsa-|sk-)/) { print $(i + 1); exit } }' <<<"$line")
    if [ -n "$blob" ] && [ -f "$file" ] && grep -qF -- "$blob" "$file"; then continue; fi
    add+=("$line")
  done <<<"$keys"
  if (( ${#add[@]} == 0 )); then
    already "That key is already installed for $user"
    return 0
  fi
  note "Key(s) for $user:"
  key_fingerprints "$(printf '%s\n' "${add[@]}")"
  if (( DRY_RUN )); then
    printf '    %swould add%s %d key(s) to %s\n' "$C_DIM" "$C_RESET" "${#add[@]}" "$file"
    done_ "Add ${#add[@]} SSH key(s) for $user"
    return 0
  fi
  grp=$(id -gn "$user")
  if ! { mkdir -p -- "$dir" && chmod 700 "$dir" && chown "$user:$grp" "$dir"; }; then
    problem "Could not create $dir."
    return 1
  fi
  [ -e "$file" ] || install -m 600 -o "$user" -g "$grp" /dev/null "$file"
  if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then printf '\n' >>"$file"; fi
  for line in "${add[@]}"; do
    printf '%s\n' "$line" >>"$file" && added=$((added + 1))
    journal_add key "$user" "$(awk '{ print $1 " " substr($2, 1, 24) "..." }' <<<"$line")"
  done
  chmod 600 "$file"
  chown "$user:$grp" "$file"
  restorecon_quiet "$dir"
  log "added $added key(s) to $file"
  done_ "Added $added SSH key(s) for $user"
}

ensure_sudo_rights() {
  local user=$1
  if id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx "$SUDO_GROUP"; then return 0; fi
  do_cmd usermod -aG "$SUDO_GROUP" "$user"
}

# A sudo rule without a password, for a user who logs in with a key only.
sudo_nopasswd() {
  local user=$1 f="/etc/sudoers.d/90-velo-harden-$1"
  if (( DRY_RUN )); then
    printf '    %swould write%s %s: %s ALL=(ALL) NOPASSWD:ALL\n' "$C_DIM" "$C_RESET" "$f" "$user"
    return 0
  fi
  [ -f "$f" ] && return 0
  install -m 440 /dev/null "$f" || return 1
  printf '# Written by velo-harden: %s logs in with an SSH key and has no password.\n%s ALL=(ALL) NOPASSWD:ALL\n' "$user" "$user" >"$f"
  if have visudo && ! visudo -cf "$f" >/dev/null 2>&1; then
    rm -f "$f"
    return 1
  fi
  journal_add keptfile "$f"
  log "wrote $f"
}

step_user() {
  step_header "Sudo user and SSH key"
  local name=$OPT_USER keys="" created=0 src_keys
  if [ -z "$name" ] && interactive; then
    explain "Optional: a personal user with sudo rights, so you do not have to work as
root all the time. Root keeps working as before."
    ask_text "Name for the new user (press Enter to skip):" && name=$REPLY_TEXT
  fi
  if [ -n "$name" ] && ! valid_username "$name"; then
    problem "'$name' cannot be a user name (use lowercase letters, digits, - and _). No user was created."
    name=""
  fi
  if [ -n "$name" ]; then
    if ! have sudo || [ ! -d /etc/sudoers.d ]; then
      pkg_install sudo || { problem "Could not install sudo, so $name was not created."; name=""; }
    fi
  fi
  if [ -n "$name" ]; then
    if id "$name" >/dev/null 2>&1; then
      already "User $name already exists"
      ensure_sudo_rights "$name"
    else
      if do_cmd useradd -m -s /bin/bash -G "$SUDO_GROUP" "$name"; then
        created=1
        journal_add user "$name"
        done_ "Created user $name with sudo rights"
      else
        log_tail
        problem "Could not create user $name."
        name=""
      fi
    fi
  fi
  KEY_USER=${name:-$LOGIN_USER}

  # SSH key: from --key / --github, or asked for.
  if [ -n "$OPT_KEY" ]; then
    if valid_key_line "$OPT_KEY"; then keys=$OPT_KEY; else problem "The key given with --key is not a valid SSH public key, so it was not installed."; fi
  elif [ -n "$OPT_GITHUB" ]; then
    local fetched line
    if fetched=$(fetch_github_keys "$OPT_GITHUB"); then
      while IFS= read -r line; do
        valid_key_line "$line" && keys+="${keys:+$'\n'}$line"
      done <<<"$fetched"
      [ -n "$keys" ] || problem "GitHub user $OPT_GITHUB has no public SSH keys, so none were installed."
    else
      problem "Could not fetch the keys of GitHub user $OPT_GITHUB, so none were installed."
    fi
  elif interactive; then
    if prompt_for_keys "$KEY_USER" "$(key_count "$KEY_USER")"; then keys=$REPLY_TEXT; fi
  fi

  # A new user without a key of its own: offer the keys of the account that
  # runs this script, so the same key works for both.
  if [ -n "$name" ] && [ -z "$keys" ] && [ "$(key_count "$name")" -eq 0 ] && [ "$name" != "$LOGIN_USER" ]; then
    src_keys="$(user_home "$LOGIN_USER")/.ssh/authorized_keys"
    if [ -s "$src_keys" ] && ask_yn "Copy the SSH keys of $LOGIN_USER to $name, so the same key works for both?" Y; then
      keys=$(grep -E '^[[:space:]]*[^#[:space:]]' "$src_keys")
    fi
  fi
  [ -n "$keys" ] && install_keys "$KEY_USER" "$keys"

  # sudo needs a password unless the user may use it without one.
  if (( created )); then
    if interactive && ask_yn "Set a password for $name now? It is asked when $name uses sudo." Y; then
      if (( DRY_RUN )); then
        printf '    %swould run:%s passwd %s\n' "$C_DIM" "$C_RESET" "$name"
      elif ! passwd "$name" <&3; then
        warn "The password was not set."
        if ask_yn "Let $name use sudo without a password instead (like most cloud images)?" Y; then
          sudo_nopasswd "$name" || problem "Could not add the sudo rule for $name."
        fi
      fi
    else
      # No password: lock nothing, but allow key logins and sudo without one.
      (( DRY_RUN )) || usermod -p '*' "$name" >/dev/null 2>&1 || true
      if sudo_nopasswd "$name"; then
        note "$name has no password: it logs in with the SSH key and uses sudo without a password."
        later "$name has no password: log in with the SSH key; sudo works without a password."
      else
        problem "Could not add the sudo rule for $name."
      fi
    fi
  fi
  if [ -z "$name" ] && [ -z "$keys" ]; then
    skipped "Sudo user and SSH key (nothing to add)"
  fi
}

# ---------------------------------------------------------------------------
# Step 4: SSH settings
# ---------------------------------------------------------------------------
root_keys_only() { case $1 in prohibit-password|without-password|no|forced-commands-only) return 0 ;; esac; return 1; }

# Values in our managed block at the top of sshd_config.
block_value() {
  [ -f "$SSHD_CONFIG" ] || return 0
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" -v k="$1" '
    index($0, b) == 1 { inb = 1; next }
    index($0, e) == 1 { inb = 0; next }
    inb && tolower($1) == tolower(k) { print $2 }' "$SSHD_CONFIG"
}

strip_block() {
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    index($0, b) == 1 { skip = 1; next }
    skip && index($0, e) == 1 { skip = 0; next }
    !skip' "$1"
}

comment_ports() { sed -E 's/^([[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+.*)$/#velo-harden# \1/'; }

# render_sshd_config PRL PA "PORTS" COMMENT_PORTS -> the new sshd_config.
# Our lines go first: for these settings sshd uses the first value it reads,
# so they win over the rest of the file and over sshd_config.d drop-ins
# (cloud images often switch passwords back on in a drop-in).
render_sshd_config() {
  local prl=$1 pa=$2 port_list=$3 cports=$4 body p
  body=$(strip_block "$SSHD_CONFIG")
  (( cports )) && body=$(comment_ports <<<"$body")
  {
    printf '%s managed block. velo-harden --undo removes it.\n' "$BLOCK_BEGIN"
    printf '# These lines come first on purpose: sshd uses the first value it reads.\n'
    [ -n "$prl" ] && printf 'PermitRootLogin %s\n' "$prl"
    if [ "$pa" = "no" ]; then
      printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n'
    fi
    for p in $port_list; do printf 'Port %s\n' "$p"; done
    printf '%s\n' "$BLOCK_END"
    printf '%s' "$body"
  }
}

# Shell code that makes sshd read its settings again, shared by this script
# and the safety-net script, so both do exactly the same.
# shellcheck disable=SC2016
reload_snippet() {
  local port_changed=$1 unit=$SSH_UNIT
  printf 'if [ -d /run/systemd/system ]; then\n'
  if (( port_changed )); then
    # A port change needs a restart. Ubuntu 22.10 and later start sshd from
    # ssh.socket, which owns the ports: stop the service, then restart the
    # socket. Open sessions survive both (KillMode=process).
    printf '  systemctl daemon-reload\n'
    printf '  if systemctl is-active --quiet ssh.socket; then\n'
    printf '    systemctl stop %s.service\n' "$unit"
    printf '    systemctl restart ssh.socket\n'
    printf '  else\n'
    printf '    systemctl restart %s.service\n' "$unit"
    printf '  fi\n'
  else
    printf '  if systemctl is-active --quiet %s.service; then systemctl reload %s.service || systemctl restart %s.service; fi\n' "$unit" "$unit" "$unit"
  fi
  printf 'else\n'
  printf '  for f in /run/sshd.pid /var/run/sshd.pid; do if [ -s "$f" ]; then kill -HUP "$(cat "$f")" && break; fi; done\n'
  printf 'fi\n'
}

reload_sshd() {
  log "reload sshd (port change: $1)"
  sh -c "$(reload_snippet "$1")" >>"$LOG_FILE" 2>&1 </dev/null
}

sshd_listening() {
  have ss || return 0
  local out
  out=$(ss -Htln "sport = :$1" 2>/dev/null)
  [ -n "$out" ]
}

wait_listening() {
  local i
  for i in 1 2 3 4 5 6 7 8; do
    sshd_listening "$1" && return 0
    sleep 1
  done
  return 1
}

# Snapshot a file for the safety net.
pending_add_file() {
  local p=$1 snap
  snap="$PENDING_DIR/$(printf '%s' "$p" | tr '/' '_')"
  if [ -e "$p" ]; then
    cp -a -- "$p" "$snap" || return 1
    printf '%s\t%s\n' "$p" "$snap" >>"$PENDING_DIR/files"
  else
    printf '%s\t-\n' "$p" >>"$PENDING_DIR/files"
  fi
}

write_revert_script() {
  local p snap
  {
    printf '#!/bin/sh\n# velo-harden safety net: puts the SSH settings back as they were.\n'
    while IFS=$'\t' read -r p snap; do
      if [ "$snap" = "-" ]; then
        printf 'rm -f %s\n' "$(shq "$p")"
      else
        printf 'cat %s > %s\n' "$(shq "$snap")" "$(shq "$p")"
      fi
    done <"$PENDING_DIR/files"
    reload_snippet "$1"
    printf 'rm -rf %s\n' "$(shq "$PENDING_DIR")"
    printf 'systemctl stop %s.timer >/dev/null 2>&1 || true\n' "$SAFETY_UNIT"
  } >"$PENDING_DIR/revert.sh"
}

# Arm a timer that runs the revert script even if this session drops.
arm_safety_net() {
  local script="$PENDING_DIR/revert.sh" cmd
  cmd="[ -f $(shq "$script") ] && /bin/sh $(shq "$script")"
  if (( SYSTEMD )) && have systemd-run; then
    systemctl stop "$SAFETY_UNIT.timer" >/dev/null 2>&1 || true
    systemctl reset-failed "$SAFETY_UNIT.service" >/dev/null 2>&1 || true
    if systemd-run --quiet --unit="$SAFETY_UNIT" --on-active="${SAFETY_SECONDS}s" \
        --timer-property=AccuracySec=1s /bin/sh -c "$cmd" >>"$LOG_FILE" 2>&1; then
      return 0
    fi
  fi
  if have setsid; then
    setsid sh -c "sleep $SAFETY_SECONDS; $cmd" >/dev/null 2>&1 </dev/null &
  else
    nohup sh -c "sleep $SAFETY_SECONDS; $cmd" >/dev/null 2>&1 </dev/null &
  fi
  disown 2>/dev/null || true
}

disarm_safety_net() {
  rm -rf -- "$PENDING_DIR"
  if (( SYSTEMD )); then systemctl stop "$SAFETY_UNIT.timer" >/dev/null 2>&1 || true; fi
}

# Put the snapshot back right now (answer "no", timeout, Ctrl+C, hang-up).
ssh_revert_now() {
  [ -f "$PENDING_DIR/revert.sh" ] || return 0
  log "safety net: reverting SSH settings ($1)"
  sh "$PENDING_DIR/revert.sh" >>"$LOG_FILE" 2>&1 </dev/null
  disarm_safety_net
  if [ -n "$PENDING_PORT" ]; then
    fw_close_port "$PENDING_PORT" tcp
    selinux_forget_port "$PENDING_PORT"
  fi
  PENDING_PORT=""
  refresh_ssh_ports
}

# Called by the INT/TERM/HUP trap set in main.
# shellcheck disable=SC2329
on_signal() {
  printf '\n'
  if [ -f "$PENDING_DIR/revert.sh" ]; then
    ssh_revert_now "stopped"
    say "  Stopped. The SSH change was not confirmed, so the previous SSH settings are back."
  else
    say "  Stopped. Changes made so far stay; run velo-harden with --undo to put them back."
  fi
  exit 130
}

login_hint() {
  local user=$1 port=$2 addr
  if addr=$(public_address); then
    if [ "$port" = "22" ]; then printf 'ssh %s@%s' "$user" "$addr"; else printf 'ssh -p %s %s@%s' "$port" "$user" "$addr"; fi
  else
    return 1
  fi
}

# Ask the person to log in from a second window. 0 = it worked.
confirm_second_login() {
  local user=$1 port=$2 port_changed=$3 hint ans=""
  say ""
  note "${C_BOLD}Keep this window open.${C_RESET} Open a second terminal and log in again:"
  say ""
  if hint=$(login_hint "$user" "$port") && { (( port_changed )) || ! behind_nat; }; then
    note "    $hint"
  elif (( port_changed )); then
    note "    ssh -p $port $user@<your server address>"
  else
    note "    the same ssh command you used for this window, as $user"
  fi
  say ""
  note "It should let you in with your key, without asking for a password."
  note "Nothing is final yet: if you answer no, or do not answer within $((CONFIRM_SECONDS / 60)) minutes,"
  note "the previous SSH settings come back by themselves."
  printf '  %sDid the new login work?%s [y/N] ' "$C_BOLD" "$C_RESET"
  if ! read -r -t "$CONFIRM_SECONDS" -u 3 ans; then
    printf '\n'
    note "No answer in time."
    return 1
  fi
  case "${ans,,}" in y|yes) return 0 ;; esac
  return 1
}

selinux_on() { have getenforce && [ "$(getenforce 2>/dev/null)" != "Disabled" ]; }

selinux_port_labeled() {
  local list
  list=$(semanage port -l 2>/dev/null | awk '$1 == "ssh_port_t" { $1 = ""; $2 = ""; print }' | tr ',' ' ')
  [[ " $list " == *" $1 "* ]]
}

selinux_allow_ssh_port() {
  local port=$1
  selinux_on || return 0
  if ! have semanage; then
    pkg_install policycoreutils-python-utils || return 1
  fi
  (( DRY_RUN )) && { printf '    %swould run:%s semanage port -a -t ssh_port_t -p tcp %s\n' "$C_DIM" "$C_RESET" "$port"; return 0; }
  selinux_port_labeled "$port" && return 0
  do_cmd semanage port -a -t ssh_port_t -p tcp "$port" || do_cmd semanage port -m -t ssh_port_t -p tcp "$port" || return 1
  journal_add selinux_port "$port"
}

selinux_forget_port() {
  journal_has_prefix selinux_port "$1" || return 0
  do_cmd semanage port -d -t ssh_port_t -p tcp "$1" || true
  journal_remove selinux_port "$1"
}

# Pick a new SSH port, or none. Sets NEW_PORT.
choose_new_port() {
  NEW_PORT=""
  local cand="" cur
  cur=${SSHD_PORTS[0]:-22}
  if [ -n "$OPT_PORT" ]; then
    cand=$OPT_PORT
  elif interactive; then
    explain "Optional: moving SSH off port $cur cuts down the automated login attempts in
your logs. It does not make a strong key any stronger, so most servers can
keep port $cur."
    ask_text "New SSH port (press Enter to keep port $cur):" && cand=$REPLY_TEXT
  fi
  [ -n "$cand" ] || return 1
  [ "$cand" = "$cur" ] && return 1
  if ! [[ $cand =~ ^[0-9]+$ ]] || (( cand < 1 || cand > 65535 )); then
    problem "'$cand' is not a port number (1-65535). The SSH port stays $cur."
    return 1
  fi
  if (( ASSUME_YES )) || ! interactive; then
    skipped "SSH port change to $cand: it needs you to confirm a login on the new port, so it is only done without --yes"
    return 1
  fi
  if (( ${#SSHD_PORTS[@]} != 1 )); then
    skipped "SSH port change: SSH listens on several ports (${SSHD_PORTS[*]}), so velo-harden leaves them as they are"
    return 1
  fi
  if cat "$SSHD_CONFIG" "$SSHD_DROPIN_DIR"/*.conf 2>/dev/null | grep -qiE '^[[:space:]]*ListenAddress[[:space:]]+[^#]*:[0-9]+[[:space:]]*$'; then
    skipped "SSH port change: a ListenAddress line sets the port, so velo-harden leaves it as it is"
    return 1
  fi
  if (( cand != cur )) && have ss && [ -n "$(ss -Htln "sport = :$cand" 2>/dev/null)" ]; then
    problem "Port $cand is already used by another program. The SSH port stays $cur."
    return 1
  fi
  if behind_nat; then
    warn "This server is reached through port forwarding (its own address, $SSH_SERVER_IP, is private)."
    warn "The forwarding points at port $cur, so moving SSH would cut you off unless your provider changes it too."
    ask_yn "Move SSH to port $cand anyway?" N || { skipped "SSH port change (kept port $cur)"; return 1; }
  fi
  NEW_PORT=$cand
  return 0
}

# Apply SSH changes with the safety net.
ssh_apply() {
  local prl=$1 pa=$2 port=$3 confirm=$4 test_user=$5
  local cur b_prl b_pa b_ports final_ports trans_ports f content port_changed=0
  local -a files=() port_files=()
  cur=${SSHD_PORTS[0]:-22}
  b_prl=$(block_value PermitRootLogin)
  b_pa=$(block_value PasswordAuthentication)
  b_ports=$(block_value Port | tr '\n' ' ')
  [ -n "$prl" ] && b_prl=$prl
  [ -n "$pa" ] && b_pa=$pa
  final_ports=${b_ports% }
  trans_ports=$final_ports
  if [ -n "$port" ]; then
    port_changed=1
    final_ports=$port
    trans_ports="$port $cur"
    for f in "$SSHD_DROPIN_DIR"/*.conf; do
      [ -f "$f" ] && grep -qiE '^[[:space:]]*Port[[:space:]]' "$f" && port_files+=("$f")
    done
  fi
  files=("$SSHD_CONFIG" "${port_files[@]}")

  if (( DRY_RUN )); then
    content=$(render_sshd_config "$b_prl" "$b_pa" "$final_ports" "$port_changed")
    show_diff "$SSHD_CONFIG" "$content"
    for f in "${port_files[@]}"; do show_diff "$f" "$(comment_ports <"$f")"; done
    if [ -n "$port" ]; then
      note "Port $port would be opened in the firewall first, and SSH would listen on both ports until you confirm."
    fi
    if (( confirm )); then
      note "You would then be asked to log in from a second window; without a yes the change undoes itself."
    fi
    done_ "Apply the SSH settings above"
    return 0
  fi

  ensure_state_dir || { problem "Could not create $STATE_DIR."; return 1; }
  rm -rf -- "$PENDING_DIR"
  mkdir -p "$PENDING_DIR" && chmod 700 "$PENDING_DIR"
  for f in "${files[@]}"; do
    if ! backup_file "$f" || ! pending_add_file "$f"; then
      problem "Could not back up $f, so SSH was not changed."
      disarm_safety_net
      return 1
    fi
  done
  write_revert_script "$port_changed"

  if [ -n "$port" ]; then
    # The firewall rule comes first, so the new port is reachable the moment
    # SSH listens on it.
    if ! fw_open_port "$port" tcp "SSH"; then
      problem "Could not open port $port in the firewall, so the SSH port stays $cur."
      disarm_safety_net
      return 1
    fi
    if ! selinux_allow_ssh_port "$port"; then
      fw_close_port "$port" tcp
      problem "SELinux would block SSH on port $port, so the SSH port stays $cur."
      disarm_safety_net
      return 1
    fi
    PENDING_PORT=$port
  fi
  (( confirm )) && arm_safety_net

  content=$(render_sshd_config "$b_prl" "$b_pa" "$trans_ports" "$port_changed")
  local wrote=0
  write_file "$SSHD_CONFIG" 600 "$content"
  [ $? -eq 2 ] && wrote=2
  for f in "${port_files[@]}"; do
    write_file "$f" 600 "$(comment_ports <"$f")"
    [ $? -eq 2 ] && wrote=2
  done
  if (( wrote == 2 )); then
    ssh_revert_now "write failed"
    problem "Could not write the SSH settings, so the old ones were put back."
    return 1
  fi

  local out
  if ! out=$(sshd_test 2>&1); then
    log "sshd -t: $out"
    ssh_revert_now "config check failed"
    problem "The new SSH settings did not pass sshd's own check, so the old ones were put back: $out"
    return 1
  fi
  if ! reload_sshd "$port_changed" || { (( port_changed )) && ! wait_listening "$port"; }; then
    ssh_revert_now "reload failed"
    problem "SSH did not come up with the new settings, so the old ones were put back. See $LOG_FILE."
    return 1
  fi

  if (( confirm )); then
    if ! confirm_second_login "$test_user" "${port:-$cur}" "$port_changed"; then
      ssh_revert_now "not confirmed"
      skipped "SSH settings: the new login was not confirmed, so the previous settings are back"
      return 0
    fi
    if (( port_changed )); then
      # Confirmed: stop listening on the old port too.
      content=$(render_sshd_config "$b_prl" "$b_pa" "$final_ports" 1)
      write_file "$SSHD_CONFIG" 600 "$content"
      if ! sshd_test >/dev/null 2>&1 || ! reload_sshd 1 || ! wait_listening "$port"; then
        write_file "$SSHD_CONFIG" 600 "$(render_sshd_config "$b_prl" "$b_pa" "$trans_ports" 1)"
        reload_sshd 1
        later "SSH still listens on port $cur as well as $port: removing $cur did not work. See $LOG_FILE."
      fi
    fi
  fi
  disarm_safety_net
  PENDING_PORT=""
  refresh_ssh_ports
  [ "$pa" = "no" ] && done_ "Password logins are off: only SSH keys can log in"
  [ -n "$prl" ] && [ "$pa" != "no" ] && done_ "Root can log in with an SSH key only, not with a password"
  [ -n "$port" ] && done_ "SSH moved to port $port"
  return 0
}

step_ssh() {
  step_header "SSH login settings"
  if [ -z "$SSHD_BIN" ]; then
    skipped "SSH settings: no OpenSSH server is installed"
    return 0
  fi
  local out
  if ! out=$(sshd_test 2>&1); then
    skipped "SSH settings: the current SSH configuration does not pass sshd's own check, so velo-harden leaves it alone"
    note "sshd -t says: $out"
    return 0
  fi
  refresh_ssh_ports
  local prl pa test_user want_prl="" want_pa="" confirm=0 port=""
  prl=$(sshd_value permitrootlogin)
  pa=$(sshd_value passwordauthentication)
  test_user=${KEY_USER:-$LOGIN_USER}
  explain "SSH keys cannot be guessed; passwords can. This step can switch logins to
keys only. You test a new login in a second window first, and if that does not
work, or you do not answer, everything goes back by itself."
  note "Now: root login '${prl/without-password/prohibit-password}', password login '${pa:-?}', port ${SSHD_PORTS[*]}."

  if [ "$pa" = "no" ] && root_keys_only "$prl"; then
    already "Password logins are already off; only SSH keys can log in"
  elif [ "$(key_count "$test_user")" -eq 0 ]; then
    skipped "Password logins stay on: $test_user has no SSH key yet. Add one in the step before, then run velo-harden again"
  elif interactive; then
    [ "$SESSION_AUTH" = "publickey" ] && [ "$test_user" = "$LOGIN_USER" ] && note "You logged in with an SSH key just now. Good."
    if ask_yn "Turn off password logins, after you check that your key works?" Y; then
      want_pa=no
      root_keys_only "$prl" || want_prl=prohibit-password
      confirm=1
    else
      skipped "Password logins stay on (your choice)"
    fi
  else
    if [ "$LOGIN_USER" = "root" ] && [ "$SESSION_AUTH" = "publickey" ] && ! root_keys_only "$prl"; then
      want_prl=prohibit-password
      note "You logged in as root with an SSH key, so root password logins can be turned off safely."
    fi
    if [ "$pa" != "no" ]; then
      skipped "Password logins stay on: with --yes nobody can confirm a key login in a second window. Run velo-harden without --yes for that"
    fi
  fi

  if choose_new_port; then
    port=$NEW_PORT
    confirm=1
  fi
  if [ -z "$want_prl$want_pa$port" ]; then return 0; fi
  ssh_apply "$want_prl" "$want_pa" "$port" "$confirm" "$test_user"
}

# ---------------------------------------------------------------------------
# Step 5: firewall
# ---------------------------------------------------------------------------
fw_tool() { if [ "$FAMILY" = "debian" ]; then printf 'ufw'; else printf 'firewalld'; fi; }

ufw_active() {
  have ufw || return 1
  local s
  s=$(ufw status 2>/dev/null) || return 1
  [[ $s == "Status: active"* ]]
}

firewalld_running() { svc_active firewalld; }

fw_active() { if [ "$(fw_tool)" = "ufw" ]; then ufw_active; else firewalld_running; fi; }

fwd_zone() {
  local z=""
  if firewalld_running; then z=$(firewall-cmd --get-default-zone 2>/dev/null)
  elif have firewall-offline-cmd; then z=$(firewall-offline-cmd --get-default-zone 2>/dev/null)
  fi
  printf '%s' "${z:-public}"
}

# A firewall that velo-harden does not manage.
other_firewall() {
  if [ "$FAMILY" = "debian" ]; then
    svc_active firewalld && { printf 'firewalld'; return 0; }
  else
    ufw_active && { printf 'ufw'; return 0; }
  fi
  svc_active nftables && { printf 'nftables'; return 0; }
  svc_active iptables && { printf 'iptables'; return 0; }
  svc_active netfilter-persistent && { printf 'iptables-persistent'; return 0; }
  return 1
}

# Allow PORT/PROTO. Returns 1 on failure. Works whether the firewall is on or off.
fw_open_port() {
  local port=$1 proto=$2 label=$3 out zone
  if [ "$(fw_tool)" = "ufw" ]; then
    if (( DRY_RUN )); then
      printf '    %swould run:%s ufw allow %s/%s\n' "$C_DIM" "$C_RESET" "$port" "$proto"
      return 0
    fi
    have ufw || return 0
    log "+ ufw allow $port/$proto comment velo-harden: $label"
    out=$(ufw allow "$port/$proto" comment "velo-harden: $label" 2>&1) || { log "$out"; return 1; }
    log "$out"
    [[ $out == *Skipping* ]] || journal_add ufw_rule "$port/$proto"
    return 0
  fi
  if (( DRY_RUN )); then
    printf '    %swould run:%s firewall-cmd --permanent --add-port=%s/%s\n' "$C_DIM" "$C_RESET" "$port" "$proto"
    return 0
  fi
  if ! have firewall-cmd && ! have firewall-offline-cmd; then return 0; fi
  zone=$(fwd_zone)
  if firewalld_running; then
    firewall-cmd --permanent --zone="$zone" --query-port="$port/$proto" >/dev/null 2>&1 && return 0
    if [ "$port/$proto" = "22/tcp" ] && firewall-cmd --permanent --zone="$zone" --query-service=ssh >/dev/null 2>&1; then return 0; fi
    do_cmd firewall-cmd --permanent --zone="$zone" --add-port="$port/$proto" || return 1
    do_cmd firewall-cmd --zone="$zone" --add-port="$port/$proto" || return 1
  else
    have firewall-offline-cmd || return 0
    firewall-offline-cmd --zone="$zone" --query-port="$port/$proto" >/dev/null 2>&1 && return 0
    if [ "$port/$proto" = "22/tcp" ] && firewall-offline-cmd --zone="$zone" --query-service=ssh >/dev/null 2>&1; then return 0; fi
    do_cmd firewall-offline-cmd --zone="$zone" --add-port="$port/$proto" || return 1
  fi
  journal_add fwd_port "$zone" "$port/$proto"
}

# Remove a rule velo-harden added in this run (used when an SSH port change is rolled back).
fw_close_port() {
  local port=$1 proto=$2 zone
  if journal_has_prefix ufw_rule "$port/$proto"; then
    do_cmd ufw delete allow "$port/$proto" || true
    journal_remove ufw_rule "$port/$proto"
  fi
  zone=$(fwd_zone)
  if journal_has_prefix fwd_port "$zone" "$port/$proto"; then
    if firewalld_running; then
      do_cmd firewall-cmd --permanent --zone="$zone" --remove-port="$port/$proto" || true
      do_cmd firewall-cmd --zone="$zone" --remove-port="$port/$proto" || true
    else
      do_cmd firewall-offline-cmd --zone="$zone" --remove-port="$port/$proto" || true
    fi
    journal_remove fwd_port "$zone" "$port/$proto"
  fi
}

# Services that accept connections from outside right now: "port proto program".
list_public_listeners() {
  have ss || return 1
  ss -H -lntup 2>/dev/null | awk '
    {
      proto = $1; loc = $5; proc = $0
      if (proc ~ /users:\(\("/) { sub(/.*users:\(\("/, "", proc); sub(/".*/, "", proc) } else proc = "?"
      n = split(loc, a, ":"); port = a[n]
      addr = substr(loc, 1, length(loc) - length(port) - 1)
      gsub(/^\[|\]$/, "", addr); sub(/%.*/, "", addr)
      if (addr ~ /^127\./ || addr == "::1" || addr ~ /^fe80/) next
      if (proto == "udp" && (port == 68 || port == 546)) next
      if (port !~ /^[0-9]+$/) next
      key = port "/" proto
      if (!(key in seen)) { seen[key] = 1; print port, proto, proc }
    }'
}

step_firewall() {
  step_header "Firewall"
  if (( APP_CONTAINER )); then
    skipped "Firewall: this is a $(virt_label); its host controls the network"
    return 0
  fi
  local other
  if other=$(other_firewall); then
    already "A firewall is already running ($other). velo-harden leaves it alone, so nothing you set up stops working"
    return 0
  fi
  refresh_ssh_ports
  local tool active=0 port proto proc keep=1 i
  local -a ex_port=() ex_proto=() ex_proc=()
  tool=$(fw_tool)
  fw_active && active=1
  while read -r port proto proc; do
    [ -n "$port" ] || continue
    if [ "$proto" = "tcp" ] && [[ " ${SSH_PORTS[*]} " == *" $port "* ]]; then continue; fi
    ex_port+=("$port")
    ex_proto+=("$proto")
    ex_proc+=("$proc")
  done < <(list_public_listeners)

  if (( active )); then
    note "The firewall ($tool) is already on. Making sure SSH stays allowed."
  else
    explain "A firewall blocks every incoming connection you have not allowed. SSH is
allowed first, on the port you use now (${SSH_PORTS[*]}), so you stay connected.
Outgoing connections are not affected."
  fi
  if (( ${#ex_port[@]} )); then
    note "These programs also accept connections from outside right now:"
    for i in "${!ex_port[@]}"; do note "    ${ex_port[i]}/${ex_proto[i]} (${ex_proc[i]})"; done
    ask_yn "Keep them reachable?" Y || keep=0
  fi
  if (( ! active )) && ! ask_yn "Turn on the firewall ($tool)?" Y; then
    skipped "Firewall (you chose to skip it)"
    return 0
  fi
  if [ "$tool" = "firewalld" ] && (( ! SYSTEMD )); then
    skipped "Firewall: firewalld needs systemd, which is not running here"
    return 0
  fi
  if [ "$tool" = "firewalld" ] && (( ! DRY_RUN )); then svc_remember firewalld; fi
  if ! pkg_install "$tool"; then
    problem "Could not install $tool, so the firewall is not on."
    return 0
  fi
  for port in "${SSH_PORTS[@]}"; do
    fw_open_port "$port" tcp "SSH" || { problem "Could not allow SSH port $port, so the firewall was not turned on."; return 0; }
  done
  if (( keep )); then
    for i in "${!ex_port[@]}"; do
      fw_open_port "${ex_port[i]}" "${ex_proto[i]}" "${ex_proc[i]}" || warn "Could not allow ${ex_port[i]}/${ex_proto[i]}."
    done
  fi
  if (( ! active )); then
    if (( DRY_RUN )); then
      if [ "$tool" = "ufw" ]; then do_cmd ufw --force enable; else do_cmd systemctl enable --now firewalld; fi
    elif [ "$tool" = "ufw" ]; then
      do_cmd ufw --force enable
      if ufw_active; then
        journal_add ufw_enabled
      else
        do_cmd ufw --force disable || true
        log_tail
        problem "The firewall could not start here ($(virt_label)), so it was left off. Nothing is blocked. Your provider's panel firewall can do this job instead."
        return 0
      fi
    else
      svc_enable firewalld
      # Give it a moment: it can take a few seconds on a small VM.
      local _
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        firewalld_running && break
        sleep 1
      done
      if ! firewalld_running; then
        do_cmd systemctl disable --now firewalld || true
        log_tail
        problem "firewalld could not start here, so it was left off. Nothing is blocked."
        return 0
      fi
    fi
  fi
  local opened="SSH (${SSH_PORTS[*]})"
  (( keep && ${#ex_port[@]} )) && opened+=" and ${#ex_port[@]} other service(s)"
  done_ "Firewall on ($tool): incoming connections are blocked except $opened"
  if [ "$tool" = "ufw" ]; then
    later "To open another port later: ufw allow PORT/tcp"
  else
    later "To open another port later: firewall-cmd --permanent --add-port=PORT/tcp && firewall-cmd --reload"
  fi
  if have docker; then
    later "Docker publishes container ports past the firewall rules. Publish them on 127.0.0.1 if they should stay private."
  fi
  (( keep )) || later "Only SSH is open in the firewall now."
}

# ---------------------------------------------------------------------------
# Step 6: fail2ban
# ---------------------------------------------------------------------------
step_fail2ban() {
  step_header "Block repeated failed logins (fail2ban)"
  if [ -z "$SSHD_BIN" ]; then
    skipped "fail2ban: no SSH server to protect"
    return 0
  fi
  if (( ! SYSTEMD )); then
    skipped "fail2ban: it needs systemd, which is not running here"
    return 0
  fi
  if svc_active fail2ban && [ ! -f "$F2B_JAIL" ]; then
    already "fail2ban is already running with your own settings; velo-harden leaves them alone"
    return 0
  fi
  refresh_ssh_ports
  local ignore="127.0.0.1/8 ::1" banaction ports content rc new_file=0
  local -a pkgs=()
  if [ -n "$SSH_CLIENT_IP" ] && ! is_private_ip "$SSH_CLIENT_IP"; then ignore+=" $SSH_CLIENT_IP"; fi
  explain "fail2ban watches SSH logins and blocks an address for one hour after 5
failed attempts within 10 minutes. It stops password-guessing bots."
  if [[ $ignore == *" $SSH_CLIENT_IP" ]] && [ -n "$SSH_CLIENT_IP" ]; then
    note "Your current address, $SSH_CLIENT_IP, is never blocked."
  fi
  if ! ask_yn "Set up fail2ban?" Y; then
    skipped "fail2ban (you chose to skip it)"
    return 0
  fi
  if [ "$PKG" = "dnf" ]; then
    if (( ! IS_FEDORA )) && ! pkg_installed epel-release; then
      note "On $OS_PRETTY, fail2ban comes from EPEL, the extra package repository the"
      note "Fedora project maintains for enterprise Linux. velo-harden adds it."
      pkg_install epel-release || { problem "Could not add EPEL, so fail2ban is not installed."; return 0; }
    fi
  fi
  if ufw_active; then banaction=ufw
  elif firewalld_running; then banaction=firewallcmd-rich-rules
  elif have nft; then banaction=nftables-multiport
  elif have iptables; then banaction=iptables-multiport
  else
    pkg_install nftables || { problem "Could not install nftables, which fail2ban needs to block addresses."; return 0; }
    banaction=nftables-multiport
  fi
  ports=$(IFS=,; printf '%s' "${SSH_PORTS[*]}")
  # The systemd backend reads the journal, which works on every supported
  # system, also on Debian 12 and later where /var/log/auth.log is gone.
  content="# Written by velo-harden. Remove this file (or run velo-harden --undo) to go back.
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
ignoreip = $ignore

[sshd]
enabled = true
port = $ports
backend = systemd
banaction = $banaction"
  # Remember the service state before the package exists: Debian and Ubuntu
  # start fail2ban as soon as it is installed, and --undo must stop it again.
  (( DRY_RUN )) || svc_remember fail2ban
  # Write the jail before installing, so fail2ban starts with it right away.
  [ -e "$F2B_JAIL" ] || new_file=1
  write_file "$F2B_JAIL" 644 "$content"
  rc=$?
  if (( rc == 2 )); then problem "Could not write $F2B_JAIL."; return 0; fi
  if [ "$PKG" = "apt" ]; then
    pkgs=(fail2ban python3-systemd)
  else
    pkgs=(fail2ban-server fail2ban-systemd)
    firewalld_running && pkgs+=(fail2ban-firewalld)
  fi
  if ! pkg_install "${pkgs[@]}" && ! pkg_install fail2ban; then
    if (( new_file && ! DRY_RUN )); then
      rm -f "$F2B_JAIL"
      journal_remove created "$F2B_JAIL"
    fi
    problem "Could not install fail2ban. Nothing else was changed for it."
    return 0
  fi
  if [ "$PKG" = "dnf" ] && selinux_on; then pkg_install fail2ban-selinux >/dev/null 2>&1 || true; fi
  if (( rc == 1 )) && svc_active fail2ban; then
    already "fail2ban already protects SSH"
    return 0
  fi
  if svc_active fail2ban; then
    do_cmd systemctl restart fail2ban
  else
    svc_enable fail2ban
  fi
  if (( ! DRY_RUN )); then
    local i up=0
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
      if fail2ban-client status sshd >/dev/null 2>&1; then up=1; break; fi
      sleep 1
    done
    if (( ! up )); then
      log_tail
      problem "fail2ban is installed but did not start. Everything else works as before. See: journalctl -u fail2ban"
      return 0
    fi
  fi
  done_ "fail2ban protects SSH: 5 failed logins in 10 minutes block an address for 1 hour"
}

# ---------------------------------------------------------------------------
# Step 7: swap
# ---------------------------------------------------------------------------
step_swap() {
  step_header "Swap file"
  if in_container; then
    skipped "Swap: containers use the memory settings of their host"
    return 0
  fi
  if [ -n "$(awk 'NR > 1' /proc/swaps 2>/dev/null)" ]; then
    already "Swap is already set up"
    return 0
  fi
  local mem_kb size_mb avail_kb fstype
  mem_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)
  if (( mem_kb >= 2097152 )); then
    skipped "Swap: this server has 2 GB of memory or more, so it is not needed"
    return 0
  fi
  size_mb=1024
  (( mem_kb > 1048576 )) && size_mb=2048
  if [ -e "$SWAPFILE" ]; then
    skipped "Swap: a file called $SWAPFILE already exists, so velo-harden does not touch it"
    return 0
  fi
  avail_kb=$(df -Pk / | awk 'NR == 2 { print $4 }')
  if (( avail_kb < (size_mb + 1024) * 1024 )); then
    skipped "Swap: not enough free disk space for a ${size_mb} MB swap file"
    return 0
  fi
  explain "This server has less than 2 GB of memory and no swap. A ${size_mb} MB swap file
gives it room to breathe, so a busy moment slows things down instead of
stopping a program. It uses ${size_mb} MB of disk."
  if ! ask_yn "Create a ${size_mb} MB swap file?" Y; then
    skipped "Swap (you chose to skip it)"
    return 0
  fi
  fstype=$(stat -f -c %T / 2>/dev/null)
  if (( DRY_RUN )); then
    if [ "$fstype" = "btrfs" ]; then do_cmd btrfs filesystem mkswapfile --size "${size_mb}m" "$SWAPFILE"
    else do_cmd fallocate -l "${size_mb}M" "$SWAPFILE"; do_cmd chmod 600 "$SWAPFILE"; do_cmd mkswap "$SWAPFILE"; fi
    do_cmd swapon "$SWAPFILE"
  else
    local made=0
    if [ "$fstype" = "btrfs" ]; then
      have btrfs && do_cmd btrfs filesystem mkswapfile --size "${size_mb}m" "$SWAPFILE" && made=1
    else
      if do_cmd fallocate -l "${size_mb}M" "$SWAPFILE" || do_cmd dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb"; then
        do_cmd chmod 600 "$SWAPFILE" && do_cmd mkswap "$SWAPFILE" && made=1
      fi
    fi
    if (( ! made )) || ! do_cmd swapon "$SWAPFILE"; then
      rm -f "$SWAPFILE"
      log_tail
      problem "This server does not accept a swap file, so none was added."
      return 0
    fi
    journal_add swap "$SWAPFILE"
  fi
  if ! grep -qE "^[[:space:]]*${SWAPFILE}[[:space:]]" /etc/fstab 2>/dev/null; then
    write_file /etc/fstab 644 "$(cat /etc/fstab 2>/dev/null)
$SWAPFILE none swap sw 0 0"
  fi
  done_ "Added a ${size_mb} MB swap file ($SWAPFILE), also after a restart"
}

# ---------------------------------------------------------------------------
# Step 8: time sync
# ---------------------------------------------------------------------------
step_time() {
  step_header "Time sync"
  if in_container; then
    skipped "Time sync: containers use the clock of their host"
    return 0
  fi
  if (( ! SYSTEMD )) || ! have timedatectl; then
    skipped "Time sync: needs systemd, which is not running here"
    return 0
  fi
  local ntp
  ntp=$(timedatectl show -p NTP --value 2>/dev/null) || ntp=""
  if [ "$ntp" = "yes" ] || svc_active chronyd || svc_active chrony; then
    already "The clock is already kept in sync automatically"
    return 0
  fi
  explain "Keeps the clock exact. Logs, certificates and two-factor codes depend on it."
  if ! ask_yn "Turn on automatic time sync?" Y; then
    skipped "Time sync (you chose to skip it)"
    return 0
  fi
  if [ "$PKG" = "apt" ]; then
    if ! pkg_installed chrony && ! pkg_installed systemd-timesyncd && ! pkg_installed ntpsec && ! pkg_installed ntp; then
      pkg_install systemd-timesyncd || { problem "Could not install systemd-timesyncd."; return 0; }
    fi
  else
    pkg_install chrony || { problem "Could not install chrony."; return 0; }
  fi
  journal_add ntp "${ntp:-no}"
  do_cmd timedatectl set-ntp true || { log_tail; problem "Could not turn on time sync."; return 0; }
  done_ "Automatic time sync is on"
}

# ---------------------------------------------------------------------------
# Step 9: kernel settings
# ---------------------------------------------------------------------------
# key=value. Only settings that cannot break a normal server: no changes to
# IP forwarding, rp_filter or IPv6, so Docker, WireGuard and routers keep working.
SYSCTL_SETTINGS=(
  "net.ipv4.tcp_syncookies=1"
  "net.ipv4.conf.all.accept_redirects=0"
  "net.ipv4.conf.default.accept_redirects=0"
  "net.ipv6.conf.all.accept_redirects=0"
  "net.ipv6.conf.default.accept_redirects=0"
  "net.ipv4.conf.all.send_redirects=0"
  "net.ipv4.conf.default.send_redirects=0"
  "net.ipv4.conf.all.accept_source_route=0"
  "net.ipv4.conf.default.accept_source_route=0"
  "net.ipv6.conf.all.accept_source_route=0"
  "net.ipv6.conf.default.accept_source_route=0"
  "net.ipv4.icmp_echo_ignore_broadcasts=1"
  "net.ipv4.icmp_ignore_bogus_error_responses=1"
  "kernel.kptr_restrict=1"
  "kernel.dmesg_restrict=1"
  "kernel.yama.ptrace_scope=1"
  "fs.protected_hardlinks=1"
  "fs.protected_symlinks=1"
)

step_sysctl() {
  step_header "Kernel network and security settings"
  local entry key want cur path ro=0 content rc
  local -a lines=() changes=()
  for entry in "${SYSCTL_SETTINGS[@]}"; do
    key=${entry%%=*}
    want=${entry#*=}
    path="/proc/sys/${key//.//}"
    [ -e "$path" ] || continue
    cur=$(cat "$path" 2>/dev/null) || continue
    if [ ! -w "$path" ]; then ro=$((ro + 1)); continue; fi
    lines+=("$key = $want")
    [ "$cur" = "$want" ] || changes+=("$key|$cur|$want")
  done
  if (( ${#lines[@]} == 0 )); then
    skipped "Kernel settings: this $(virt_label) does not allow changing them (normal for containers)"
    return 0
  fi
  content="# Written by velo-harden: safe kernel network and security settings.
# Remove this file (or run velo-harden --undo) to go back to the defaults.
$(printf '%s\n' "${lines[@]}")"
  if (( ${#changes[@]} == 0 )) && [ -f "$SYSCTL_FILE" ] && [ "$(cat "$SYSCTL_FILE")" = "$content" ]; then
    already "Kernel settings are already hardened"
    return 0
  fi
  explain "Small, safe kernel settings: ignore forged network redirects, resist SYN
floods, and hide kernel details from normal users. IP forwarding, Docker and
VPNs are not touched."
  (( ro )) && note "$ro setting(s) are controlled by the host here and are left out."
  for entry in "${changes[@]}"; do
    IFS='|' read -r key cur want <<<"$entry"
    note "    $key: $cur -> $want"
  done
  if ! ask_yn "Apply these kernel settings?" Y; then
    skipped "Kernel settings (you chose to skip them)"
    return 0
  fi
  local failed=0
  for entry in "${changes[@]}"; do
    IFS='|' read -r key cur want <<<"$entry"
    path="/proc/sys/${key//.//}"
    if (( DRY_RUN )); then
      printf '    %swould set:%s %s = %s\n' "$C_DIM" "$C_RESET" "$key" "$want"
      continue
    fi
    journal_has_prefix sysctl "$key" || journal_add sysctl "$key" "$cur"
    if ! printf '%s\n' "$want" >"$path" 2>/dev/null; then
      failed=$((failed + 1))
      journal_remove sysctl "$key" "$cur"
      content=$(grep -v "^$key = " <<<"$content")
    fi
  done
  write_file "$SYSCTL_FILE" 644 "$content"
  rc=$?
  (( rc == 2 )) && { problem "Could not write $SYSCTL_FILE."; return 0; }
  (( failed )) && note "$failed setting(s) could not be changed here and were left out."
  done_ "Kernel settings hardened ($SYSCTL_FILE, also after a restart)"
}

# ---------------------------------------------------------------------------
# Undo
# ---------------------------------------------------------------------------
undo_describe() {
  local t=$1 a=$2 b=$3
  case $t in
    backup) printf 'Put back %s from %s%s' "$a" "$a" "$BAK" ;;
    created) printf 'Remove %s (added by velo-harden)' "$a" ;;
    ufw_enabled) printf 'Turn the ufw firewall off again' ;;
    ufw_rule) printf 'Remove the firewall rule for %s (only if the firewall goes off)' "$a" ;;
    fwd_port) printf 'Remove %s from firewalld zone %s' "$b" "$a" ;;
    svc)
      if [ "$3" = "active" ]; then printf 'Leave %s running, as it was before' "$a"
      else printf 'Stop %s and keep it off at boot, as it was before' "$a"; fi
      ;;
    swap) printf 'Turn off and delete the swap file %s' "$a" ;;
    sysctl) printf 'Set %s back to %s' "$a" "$b" ;;
    selinux_port) printf 'Remove the SELinux SSH label from port %s' "$a" ;;
    ntp) printf 'Turn automatic time sync back off' ;;
    pkg) printf 'Keep package %s (removing software could break things that now use it)' "$a" ;;
    user) printf 'Keep user %s and its files (remove it yourself with: userdel -r %s)' "$a" "$a" ;;
    key) printf 'Keep the SSH key %s for %s, so you can still log in' "$b" "$a" ;;
    keptfile) printf 'Keep %s' "$a" ;;
    *) printf 'Unknown entry: %s' "$t" ;;
  esac
}

undo_restore_file() {
  local p=$1 stamp=$2 keep
  if [ ! -e "$p$BAK" ]; then
    warn "The backup $p$BAK is missing, so $p stays as it is."
    return 1
  fi
  if [ -e "$p" ] && ! cmp -s "$p" "$p$BAK"; then
    keep="$STATE_DIR/undo-$stamp$p"
    mkdir -p "$(dirname "$keep")" && cp -a -- "$p" "$keep"
  fi
  if [ -e "$p" ]; then cat -- "$p$BAK" >"$p"; else cp -a -- "$p$BAK" "$p"; fi && rm -f -- "$p$BAK"
}

do_undo() {
  say ""
  say "${C_BOLD}velo-harden $VH_VERSION: undo${C_RESET}"
  if [ ! -s "$JOURNAL" ]; then
    say "  Nothing to undo: velo-harden has not changed this server, or it was already undone."
    exit 0
  fi
  local -a entries=()
  local entry t a b c
  mapfile -t entries < <(tac "$JOURNAL")
  say "  This puts the server back the way it was before velo-harden:"
  for entry in "${entries[@]}"; do
    IFS=$'\t' read -r t a b c <<<"$entry"
    note "  - $(undo_describe "$t" "$a" "${b:-}" "${c:-}")"
  done
  note "Package updates that were installed stay installed."
  if (( DRY_RUN )); then
    say "  Dry run: nothing was changed."
    exit 0
  fi
  if ! ask_yn "Undo these changes now?" Y; then
    say "  Nothing was changed."
    exit 0
  fi
  local stamp ssh_touched=0 f2b_touched=0 port_touched=0
  stamp=$(date +%Y%m%d-%H%M%S)
  for entry in "${entries[@]}"; do
    IFS=$'\t' read -r t a b c <<<"$entry"
    case $t in
      backup)
        undo_restore_file "$a" "$stamp" && ok "Put back $a"
        [[ $a == /etc/ssh/* ]] && ssh_touched=1 && port_touched=1
        [[ $a == /etc/fail2ban/* ]] && f2b_touched=1
        ;;
      created)
        if [ -e "$a" ]; then rm -f -- "$a" && ok "Removed $a"; fi
        [[ $a == /etc/ssh/* ]] && ssh_touched=1
        [[ $a == /etc/fail2ban/* ]] && f2b_touched=1
        ;;
      ufw_enabled)
        do_cmd ufw --force disable && ok "Turned the ufw firewall off"
        ;;
      ufw_rule)
        if ufw_active; then
          note "Kept the firewall rule for $a: the firewall stays on, and removing it could close a port in use."
        else
          do_cmd ufw delete allow "$a" && ok "Removed the firewall rule for $a"
        fi
        ;;
      fwd_port)
        if firewalld_running; then
          note "Kept $b open in firewalld: it stays on, and removing the port could close something in use."
        elif have firewall-offline-cmd; then
          do_cmd firewall-offline-cmd --zone="$a" --remove-port="$b" && ok "Removed $b from firewalld"
        fi
        ;;
      svc)
        if have systemctl; then
          [ "$c" = "active" ] || do_cmd systemctl stop "$a" || true
          case $b in
            enabled|enabled-runtime|static|indirect|generated|alias|linked) ;;
            *) do_cmd systemctl disable "$a" || true ;;
          esac
          ok "Put $a back as it was"
        fi
        ;;
      swap)
        do_cmd swapoff "$a" || true
        rm -f -- "$a" && ok "Removed the swap file $a"
        ;;
      sysctl)
        if printf '%s\n' "$b" >"/proc/sys/${a//.//}" 2>/dev/null; then ok "Set $a back to $b"; else warn "Could not set $a back to $b; it returns to that after a restart."; fi
        ;;
      selinux_port)
        do_cmd semanage port -d -t ssh_port_t -p tcp "$a" && ok "Removed the SELinux SSH label from port $a"
        ;;
      ntp)
        [ "$a" = "yes" ] || { do_cmd timedatectl set-ntp false && ok "Turned automatic time sync back off"; }
        ;;
      pkg|user|key|keptfile) ;;
    esac
  done
  if (( ssh_touched )) && [ -n "$SSHD_BIN" ]; then
    ensure_privsep_dir
    if sshd_test >>"$LOG_FILE" 2>&1; then
      reload_sshd "$port_touched" && ok "SSH reloaded with its previous settings (open sessions stay connected)"
    else
      problem "The restored SSH settings do not pass sshd's check, so SSH was not reloaded. It keeps running as it is. Run 'sshd -t' to see why."
    fi
  fi
  if (( f2b_touched )) && svc_active fail2ban; then do_cmd fail2ban-client reload || true; fi
  mv -- "$JOURNAL" "$STATE_DIR/journal.undone-$stamp"
  say ""
  say "  Done. The server is back to how it was before velo-harden, apart from"
  say "  installed packages and updates, users and SSH keys, which stay."
  [ -d "$STATE_DIR/undo-$stamp" ] && say "  Files you had edited since are kept in $STATE_DIR/undo-$stamp."
  say ""
  say "  $VH_FOOTER"
  (( ${#SUM_FAIL[@]} )) && exit 3
  exit 0
}

# ---------------------------------------------------------------------------
# Start, summary, options
# ---------------------------------------------------------------------------
reboot_needed() {
  in_container && return 1
  if [ "$FAMILY" = "debian" ]; then
    [ -f /run/reboot-required ] || [ -f /var/run/reboot-required ]
    return
  fi
  local newest
  newest=$(rpm -q --qf '%{BUILDTIME} %{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core kernel 2>/dev/null | grep -v 'not installed' | sort -n | tail -n 1 | cut -d' ' -f2)
  [ -n "$newest" ] && [ "$newest" != "$(uname -r)" ]
}

print_summary() {
  local i
  say ""
  say "${C_BOLD}Summary${C_RESET}"
  (( DRY_RUN )) && say "  Dry run: nothing was changed. Run again without --dry-run to apply this."
  if (( ${#SUM_DONE[@]} )); then
    if (( DRY_RUN )); then say "  Would change:"; else say "  Changed:"; fi
    for i in "${SUM_DONE[@]}"; do say "    + $i"; done
  fi
  if (( ${#SUM_OK[@]} )); then
    say "  Already in place:"
    for i in "${SUM_OK[@]}"; do say "    = $i"; done
  fi
  if (( ${#SUM_SKIP[@]} )); then
    say "  Left as it was:"
    for i in "${SUM_SKIP[@]}"; do say "    - $i"; done
  fi
  if (( ${#SUM_FAIL[@]} )); then
    say "  Needs a look:"
    for i in "${SUM_FAIL[@]}"; do say "    ! $i"; done
  fi
  if (( ! DRY_RUN )) && reboot_needed; then
    later "A restart finishes the kernel update. Run 'reboot' when it suits you; nothing restarts by itself."
  fi
  if (( ${#SUM_NOTE[@]} )); then
    say "  Good to know:"
    for i in "${SUM_NOTE[@]}"; do say "    * $i"; done
  fi
  if (( ! DRY_RUN )) && [ -s "$JOURNAL" ]; then
    say ""
    say "  Every file velo-harden changed has a backup next to it, ending in $BAK."
    say "  To undo it all:  curl -sL $VH_URL | bash -s -- --undo"
    say "  Full log:        $LOG_FILE"
  fi
  say ""
  say "  $VH_FOOTER"
}

usage() {
  cat <<EOF
velo-harden $VH_VERSION - secure a fresh Linux VPS, safely

Usage:
  curl -sL $VH_URL | bash                     interactive (recommended)
  curl -sL $VH_URL | bash -s -- --dry-run     show what would change
  curl -sL $VH_URL | bash -s -- --yes         no questions, safe defaults
  curl -sL $VH_URL | bash -s -- --undo        put every backup back

Options:
  -y, --yes            Answer every question with its safe default.
  -n, --dry-run        Change nothing; show exactly what would change.
      --undo           Undo the changes of earlier runs and restore the backups.
      --only STEPS     Run only these steps, comma separated.
      --skip STEPS     Skip these steps, comma separated.
      --user NAME      Create this sudo user (or use it, if it exists).
      --key "KEY"      Install this SSH public key (for --user, or for you).
      --github NAME    Install the public SSH keys of this GitHub user.
      --ssh-port PORT  Move SSH to PORT. Needs a confirmed login on the new
                       port, so it is not done together with --yes.
      --no-color       Plain output.
  -h, --help           Show this help.
  -V, --version        Show the version.

Steps: ${ALL_STEPS// /, }

Docs and source: $VH_REPO
EOF
}

check_steps() {
  local s
  for s in ${1//,/ }; do
    [[ " $ALL_STEPS " == *" $s "* ]] || die "Unknown step '$s'. Steps are: ${ALL_STEPS// /, }"
  done
}

run_step() {
  case $1 in
    update) step_update ;;
    autoupdates) step_autoupdates ;;
    user) step_user ;;
    ssh) step_ssh ;;
    firewall) step_firewall ;;
    fail2ban) step_fail2ban ;;
    swap) step_swap ;;
    time) step_time ;;
    sysctl) step_sysctl ;;
  esac
}

want_step() {
  local s=$1
  if [ -n "$OPT_ONLY" ] && [[ ",$OPT_ONLY," != *",$s,"* ]]; then return 1; fi
  if [ -n "$OPT_SKIP" ] && [[ ",$OPT_SKIP," == *",$s,"* ]]; then return 1; fi
  return 0
}

parse_args() {
  while [ $# -gt 0 ]; do
    case $1 in
      --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue ;;
    esac
    case $1 in
      -y|--yes) ASSUME_YES=1 ;;
      -n|--dry-run) DRY_RUN=1 ;;
      --undo) UNDO=1 ;;
      --no-color) USE_COLOR=0 ;;
      --only|--skip|--user|--key|--github|--ssh-port)
        [ $# -ge 2 ] || die "$1 needs a value. See --help."
        case $1 in
          --only) OPT_ONLY=${2// /} ;;
          --skip) OPT_SKIP=${2// /} ;;
          --user) OPT_USER=$2 ;;
          --key) OPT_KEY=$2 ;;
          --github) OPT_GITHUB=$2 ;;
          --ssh-port) OPT_PORT=$2 ;;
        esac
        shift
        ;;
      -h|--help) usage; exit 0 ;;
      -V|--version) say "velo-harden $VH_VERSION"; exit 0 ;;
      *) die "Unknown option '$1'. See --help." ;;
    esac
    shift
  done
  [ -n "$OPT_ONLY" ] && check_steps "$OPT_ONLY"
  [ -n "$OPT_SKIP" ] && check_steps "$OPT_SKIP"
  return 0
}

ensure_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  case $0 in
    bash|-bash|*/bash|sh|*/sh) ;;
    *)
      if [ -f "$0" ] && have sudo; then
        say "velo-harden needs root. Asking sudo..."
        exec sudo bash "$0" "$@"
      fi
      ;;
  esac
  die "velo-harden needs root. Run it like this: curl -sL $VH_URL | sudo bash"
}

take_lock() {
  (( DRY_RUN )) && return 0
  have flock || return 0
  local lf=/run/velo-harden.lock
  [ -d /run ] || lf=/tmp/velo-harden.lock
  { exec 9>"$lf"; } 2>/dev/null || return 0
  flock -n 9 || die "velo-harden is already running in another session. Let that one finish first."
}

welcome() {
  local mode="interactive: every step asks first" ssh_line
  (( ASSUME_YES )) && mode="automatic (--yes): every question gets its safe default"
  (( DRY_RUN )) && mode="dry run: nothing will be changed, you see what would be"
  if [ -n "$SSH_CLIENT_IP" ]; then
    ssh_line="you are connected as $LOGIN_USER from $SSH_CLIENT_IP"
    case $SESSION_AUTH in
      publickey) ssh_line+=" with an SSH key" ;;
      password|keyboard-interactive*) ssh_line+=" with a password" ;;
    esac
  else
    ssh_line="this session is not over SSH (console or local)"
  fi
  say ""
  say "${C_BOLD}velo-harden $VH_VERSION${C_RESET}  secure this server, safely"
  note "System:  ${OS_PRETTY:-$OS_ID $OS_VER}, $(virt_label)"
  note "SSH:     port ${SSHD_PORTS[*]:-22}; $ssh_line"
  note "Mode:    $mode"
  say ""
  explain "$STEP_TOTAL short steps. Each one says what it does before it changes anything.
Files are backed up first, and --undo puts them back. Keep this window open
until the end; most of the time goes to downloading packages."
}

main() {
  parse_args "$@"
  setup_colors
  ensure_root "$@"
  open_tty
  if (( ! ASSUME_YES && ! DRY_RUN && ! HAVE_TTY )); then
    die "There is no terminal to ask questions on. Add --yes to use the safe defaults, or --dry-run to only look: curl -sL $VH_URL | bash -s -- --yes"
  fi
  detect_os
  detect_virt
  if [ "$VIRT" = "wsl" ]; then
    die "This is Windows Subsystem for Linux, not a server. velo-harden is meant for a VPS; nothing was changed."
  fi
  (( DRY_RUN )) && LOG_FILE=/dev/null
  take_lock
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none
  log "velo-harden $VH_VERSION started: $*"
  detect_ssh
  trap on_signal INT TERM HUP

  if (( UNDO )); then
    do_undo
  fi

  local s
  for s in $ALL_STEPS; do want_step "$s" && STEP_TOTAL=$((STEP_TOTAL + 1)); done
  welcome
  for s in $ALL_STEPS; do
    want_step "$s" && run_step "$s"
  done
  print_summary
  log "velo-harden finished"
  (( ${#SUM_FAIL[@]} )) && exit 3
  exit 0
}

main "$@"
