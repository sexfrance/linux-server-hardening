# Changelog

All notable changes to velo-harden are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/).

## [1.0.0] - 2026-12-10

First release.

### Added

- `velo-harden.sh`, one script for Debian 11-13, Ubuntu 22.04-26.04,
  AlmaLinux, Rocky Linux and CentOS Stream 9-10, and Fedora 43-44.
- Nine steps, each explained and each skippable: package updates, automatic
  security updates (unattended-upgrades / dnf-automatic), sudo user and SSH
  key (pasted or imported from GitHub), SSH hardening with an optional port
  change, firewall (ufw / firewalld), fail2ban, swap file, time sync and safe
  kernel settings.
- Interactive by default; `--yes` for safe defaults without questions;
  `--dry-run` to see exactly what would change; `--only` and `--skip`.
- Lockout safety: password logins are only turned off after a confirmed key
  login in a second window; unconfirmed SSH changes undo themselves (answer
  no, 4-minute timeout, dropped connection, Ctrl+C, or a systemd timer if the
  script is killed); `sshd -t` before every reload; SSH ports allowed before
  the firewall goes on.
- Backups next to every changed file (`*.velo-harden.bak`), a change journal
  and `--undo`.
- Container awareness: unprivileged LXC, Docker/Podman and KVM detection;
  read-only kernel settings are left out instead of failing.
- CI: shellcheck, `bash -n`, smoke tests in Debian, Ubuntu, AlmaLinux, Rocky
  Linux, CentOS Stream and Fedora containers, and an end-to-end test of the
  lockout-safety design over real SSH sessions.

[1.0.0]: https://github.com/sexfrance/linux-server-hardening/releases/tag/v1.0.0
