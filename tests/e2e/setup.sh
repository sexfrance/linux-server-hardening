#!/usr/bin/env bash
# Runs inside the e2e container once systemd is up: a key for root, a root
# password (so password logins really are possible before the test), and a
# running SSH server.
set -euo pipefail

mkdir -p /root/.ssh
chmod 700 /root/.ssh
[ -f /root/.ssh/id_ed25519 ] || ssh-keygen -t ed25519 -N "" -C "velo-harden-e2e" -f /root/.ssh/id_ed25519 -q
cat /root/.ssh/id_ed25519.pub >/root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
echo "root:velo-e2e-password" | chpasswd
ssh-keygen -A >/dev/null

# Whatever the image uses: ssh.socket (Ubuntu 22.10+), ssh.service (Debian)
# or sshd.service (RHEL family).
ssh_up() {
  systemctl is-active --quiet ssh.socket || systemctl is-active --quiet ssh.service \
    || systemctl is-active --quiet sshd.service
}
if ! ssh_up; then
  if [ "$(systemctl is-enabled ssh.socket 2>/dev/null)" = "enabled" ]; then
    systemctl start ssh.socket
  elif systemctl cat ssh.service >/dev/null 2>&1; then
    systemctl enable --now ssh.service
  else
    systemctl enable --now sshd.service
  fi
fi

for _ in $(seq 1 20); do
  [ -n "$(ss -Htln 'sport = :22')" ] && break
  sleep 0.5
done
ssh -i /root/.ssh/id_ed25519 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR root@127.0.0.1 true
echo "e2e setup ok: root can log in with a key on port 22"
