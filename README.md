<p align="center"><img src="assets/banner.png" alt="linux-server-hardening: Secure a fresh Linux VPS in one command" width="100%"></p>

# linux-server-hardening

[![CI](https://github.com/sexfrance/linux-server-hardening/actions/workflows/ci.yml/badge.svg)](https://github.com/sexfrance/linux-server-hardening/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![ShellCheck](https://img.shields.io/badge/shellcheck-clean-brightgreen.svg)](https://www.shellcheck.net/)

**velo-harden** is a free, open-source server hardening script that secures a
fresh Linux VPS in a few minutes, without locking you out.

```bash
curl -sL https://velordp.cloud/harden.sh | bash
```

<p align="center"><img src="assets/demo.png" alt="linux-server-hardening example" width="90%"></p>

It walks you through the usual first-day security work on Ubuntu, Debian,
Rocky Linux, AlmaLinux, CentOS Stream and Fedora: package updates, unattended
security upgrades, a sudo user with your SSH key, SSH hardening with key-only
login, a ufw or firewalld firewall, fail2ban, swap, time sync and safe kernel
settings. Every step explains itself and asks first. It is lockout-safe by
design: password logins are only turned off after you have logged in with your
key in a second window, and every change can be undone.

- [Quick start](#quick-start)
- [What it does](#what-it-does)
- [Lockout-safety design](#lockout-safety-design)
- [Undo](#undo)
- [Supported systems](#supported-systems)
- [Options](#options)
- [Files it touches](#files-it-touches)
- [FAQ](#faq)
- [Testing](#testing)

## Quick start

Run it as root on the server (log in over SSH first):

```bash
curl -sL https://velordp.cloud/harden.sh | bash
```

Not root? Use `| sudo bash`. Want to read it first? Open
<https://velordp.cloud/harden.sh> in a browser, or download, read, then run:

```bash
curl -sLO https://velordp.cloud/harden.sh
less harden.sh
sudo bash harden.sh
```

Other ways to run it:

```bash
# See exactly what would change, without changing anything
curl -sL https://velordp.cloud/harden.sh | bash -s -- --dry-run

# No questions: use the safe default for every step
curl -sL https://velordp.cloud/harden.sh | bash -s -- --yes

# Add a sudo user and import your keys from GitHub, no questions
curl -sL https://velordp.cloud/harden.sh | bash -s -- --yes --user alice --github alice

# Put everything back
curl -sL https://velordp.cloud/harden.sh | bash -s -- --undo
```

`bash -s --` passes the options through the pipe. The questions are read from
your terminal, so `curl | bash` works interactively.

## What it does

Nine steps. Each one checks the current state first: if it is already done,
it says so and moves on, so running velo-harden again is safe.

| Step | What it does | Default | Skipped when |
| --- | --- | --- | --- |
| `update` | Installs the latest package updates (`apt-get upgrade --with-new-pkgs` / `dnf upgrade`). Nothing is removed and your config files are kept. | yes | you say no |
| `autoupdates` | Turns on automatic security updates: `unattended-upgrades` on Debian/Ubuntu, `dnf-automatic` with `upgrade_type = security` on the RHEL family and Fedora (all updates on CentOS Stream, which does not mark security updates). It never reboots the server. | yes | already on |
| `user` | Optionally creates a sudo user and installs an SSH public key: pasted, or imported from `https://github.com/<user>.keys`. Keys are validated, shown by fingerprint and never added twice. A new user can get the keys of the account that runs the script. | ask | nothing to add |
| `ssh` | SSH hardening: key-only login (`PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin prohibit-password`) and an optional port change, with the safety net described below. | ask | no key is installed yet |
| `firewall` | Turns on `ufw` (Debian/Ubuntu) or `firewalld` (RHEL family, Fedora) with SSH allowed first. Services that already accept connections are listed and kept reachable unless you say otherwise. | yes | another firewall already runs, or Docker/Podman container |
| `fail2ban` | Installs fail2ban (from EPEL on AlmaLinux, Rocky and CentOS Stream) with an `sshd` jail on the journal: 5 failed logins in 10 minutes block an address for 1 hour. Your current address is never blocked. | yes | fail2ban already runs with your own settings, or no systemd |
| `swap` | Adds a swap file (1 GB, or 2 GB above 1 GB of RAM) when there is no swap and less than 2 GB of RAM. On Btrfs it uses `btrfs filesystem mkswapfile`. | yes | container, swap exists, 2 GB RAM or more, not enough disk |
| `time` | Turns on time sync (`systemd-timesyncd` or `chrony`). | yes | already on, or container |
| `sysctl` | Safe kernel settings: ignores ICMP redirects and source routing, SYN cookies on, hides kernel pointers and `dmesg` from normal users, `ptrace` limited to child processes, protected hard and symbolic links. IP forwarding, `rp_filter` and IPv6 are not touched, so Docker, WireGuard and routers keep working. | yes | the setting is read-only (containers) |

Run only some steps with `--only ssh,firewall`, or leave some out with
`--skip swap,sysctl`.

At the end you get a summary: what changed, what was already in place, what
was left as it was and why, and the exact command to undo.

## Lockout-safety design

Locking yourself out of a remote server is the one mistake that is hard to
fix. velo-harden is built around not making it.

**Password logins are only turned off after a real key login.** The `ssh`
step first checks that the user you log in as has an SSH key. It then applies
the new settings and asks you to open a *second* terminal and log in with your
key, while the first session stays open. Only when you answer *yes* does the
change stay.

**Unconfirmed SSH changes undo themselves.** Before the new SSH settings go
live, velo-harden takes a snapshot of the files and arms a safety net:

- If you answer *no*, or do not answer within 4 minutes, the snapshot is put
  back and sshd reloads with the old settings.
- If your connection drops or you press Ctrl+C, a signal trap does the same.
- If the script itself is killed, a systemd timer (`velo-harden-safety-net`)
  restores the snapshot after 5 minutes. Without systemd, a detached
  background process does it.

**Every SSH change is checked before it goes live.** The new configuration
must pass `sshd -t`; if it does not, or sshd does not come back up, the old
files are restored right away. Open SSH sessions always survive a reload or
restart.

**Our settings win, visibly.** The SSH settings go in one marked block at the
top of `/etc/ssh/sshd_config`. For these options sshd uses the first value it
reads, so the block wins over the rest of the file and over
`sshd_config.d/*.conf` drop-ins (cloud images often turn passwords back on in a
drop-in). The block is easy to find and `--undo` removes it.

**Changing the SSH port is careful.** It is optional and only done
interactively. The firewall rule for the new port is added first (and the
SELinux `ssh_port_t` label on the RHEL family). SSH then listens on both the old
and the new port until you have logged in on the new one, and only then stops
listening on the old one. If the server is reached through port forwarding
(its own address is private, as on a shared-IPv4 container), velo-harden warns
that the forwarding points at the old port and defaults to keeping it. It does
not touch the port if sshd listens on several ports or a `ListenAddress` sets
one. On Ubuntu 22.10 and later, where `ssh.socket` owns the port, the socket is
restarted so the new port takes effect; open sessions stay connected.

**The firewall never cuts off SSH.** Before the firewall is turned on, it
allows every port sshd listens on *and* the port your current session came in
on. Programs that already accept connections from outside are listed and kept
reachable by default, so nothing that works now stops working. If another
firewall (nftables, iptables-persistent, or firewalld/ufw on the "wrong"
family) is already running, the step leaves it alone. If the firewall cannot
start (some containers), it is turned off again.

**`--yes` never risks your access.** Without a person to confirm a second
login, `--yes` does not turn off password logins and does not change the port.
It sets `PermitRootLogin prohibit-password` only when the system log shows that
the current session logged in as root *with a key*, which proves the key
works.

**Containers are detected, not broken.** `systemd-detect-virt` (with
fallbacks) tells an unprivileged LXC container, a Docker/Podman container and a
KVM VM apart. Inside containers velo-harden skips swap and time sync (the host
owns them), skips the firewall in application containers, and applies only the
kernel settings the container may change: it tests each one and leaves out the
read-only ones, so boot never logs sysctl errors. velo-harden itself never
loads kernel modules.

## Undo

```bash
curl -sL https://velordp.cloud/harden.sh | bash -s -- --undo
```

Every change is written to a journal (`/var/lib/velo-harden/journal`) and
every file is backed up before its first change, next to the original:
`/etc/ssh/sshd_config.velo-harden.bak`, `/etc/fstab.velo-harden.bak` and so on.
Running velo-harden again never overwrites the first backup.

`--undo` shows the list and asks, then walks the journal backwards:

- restores every backed-up file and removes the files velo-harden created;
- turns ufw off and stops firewalld, fail2ban and timers again if velo-harden
  had turned them on (firewall rules stay if the firewall stays on, because
  removing them could close a port in use);
- turns off and deletes the swap file it made;
- sets kernel settings back to their earlier values;
- removes the SELinux port label it added;
- reloads sshd after checking the restored config with `sshd -t`.

It keeps what is safer to keep: installed packages and updates, the user it
created and the SSH keys it added, so you can still log in. If you edited a
file after velo-harden changed it, your version is saved in
`/var/lib/velo-harden/undo-<time>/` before the backup goes back.

`--undo --dry-run` shows the list without changing anything.

## Supported systems

| Family | Versions | Firewall | Brute-force protection | Automatic updates |
| --- | --- | --- | --- | --- |
| Debian | 11, 12, 13 | ufw | fail2ban | unattended-upgrades |
| Ubuntu | 22.04 to 26.04 | ufw | fail2ban | unattended-upgrades |
| AlmaLinux, Rocky Linux | 9, 10 | firewalld | fail2ban (EPEL) | dnf-automatic |
| CentOS Stream | 9, 10 | firewalld | fail2ban (EPEL) | dnf-automatic |
| Fedora | 43, 44 | firewalld | fail2ban | dnf-automatic |

It runs on KVM and other virtual machines, dedicated servers, and LXC
containers (privileged and unprivileged). Other systems are refused with a
clear message before anything changes. Windows Subsystem for Linux is refused
too: it is not a server.

Needs: bash 4.4 or newer (every supported system has 5.x), root, and
`curl` or `wget` only for importing keys from GitHub.

## Options

```text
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
    --no-color       Plain output (NO_COLOR is respected too).
-h, --help           Show this help.
-V, --version        Show the version.
```

Steps: `update`, `autoupdates`, `user`, `ssh`, `firewall`, `fail2ban`, `swap`,
`time`, `sysctl`.

Without a terminal (cloud-init, CI) it refuses to guess: add `--yes` or
`--dry-run`. A new user created with `--yes` gets no password: it logs in with
its key and may use sudo without a password (a rule in
`/etc/sudoers.d/90-velo-harden-<user>`, checked with `visudo`), like the
default user of most cloud images.

Exit codes: `0` finished, `1` did not start (not root, unsupported system,
no terminal, bad option), `3` finished but a step needs a look (the summary
says which), `130` stopped with Ctrl+C.

## Files it touches

| File | Why |
| --- | --- |
| `/etc/ssh/sshd_config` | managed block at the top (and `Port` lines commented out on a port change, also in `sshd_config.d/*.conf`) |
| `/etc/apt/apt.conf.d/20auto-upgrades` | turns on unattended-upgrades |
| `/etc/dnf/automatic.conf` | `apply_updates = yes`, `upgrade_type` |
| `/etc/fail2ban/jail.d/90-velo-harden.local` | the sshd jail |
| `/etc/sysctl.d/90-velo-harden.conf` | kernel settings (your own `99-*.conf` files still win) |
| `/etc/fstab`, `/swapfile` | the swap file |
| `/etc/sudoers.d/90-velo-harden-<user>` | sudo without a password for a key-only user |
| `~user/.ssh/authorized_keys` | keys you add (appended, never replaced) |
| `/var/lib/velo-harden/` | journal, safety-net snapshot, undo copies |
| `/var/log/velo-harden.log` | log of every command it ran |

## FAQ

**Is `curl | bash` safe?** Only run scripts you trust. This one is short
enough to read: open the URL in a browser first, or download it and run it
from the file. The script is wrapped in functions and only starts on its last
line, so a download that stops halfway runs nothing.

**I am on a container with a shared IPv4 and a forwarded port. Can I move
SSH?** Keep it on port 22 inside the container: the provider forwards your
public port to 22. velo-harden warns about this and defaults to keeping the
port.

**It said it cannot change kernel settings.** Normal in containers: the host
kernel owns them. The settings the container may change are still applied.

**Does it reboot?** Never. When a kernel update needs a restart, the summary
says so and you choose when.

**I already have a firewall / fail2ban setup.** velo-harden detects it and
leaves it alone.

## Testing

Every change is checked in CI (`.github/workflows/ci.yml`):

- `shellcheck` and `bash -n` on every script.
- `tests/smoke.sh` in Debian, Ubuntu, AlmaLinux, Rocky Linux, CentOS Stream and
  Fedora containers: `--dry-run` must not change a single file under `/etc`,
  `--yes` must finish without a problem, a second `--yes` must change nothing,
  and `--undo` must put everything back.
- `tests/e2e/run.sh` in a systemd container that looks like a KVM VM, driven
  over real SSH sessions with `expect`: a full interactive run (new user, keys
  only, port change confirmed by a real second login, firewall, fail2ban), then
  `--undo`, then the three ways an SSH change can go unconfirmed (answer no,
  connection dropped, script killed with SIGKILL and rescued by the timer).

See [CONTRIBUTING.md](CONTRIBUTING.md) to run them yourself.

## License

[MIT](LICENSE). Issues and pull requests are welcome.

velo-harden by VeloRDP - fast VPS and containers in Amsterdam ([velordp.cloud](https://velordp.cloud))
