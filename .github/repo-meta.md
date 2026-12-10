# GitHub repository settings

Copy these into the repository's **About** box (gear icon on the repo page),
or apply them with the `gh` commands at the bottom. They are not used by the
code.

## Name

linux-server-hardening

## Description (337 of 350 characters)

velo-harden: a free one-line script that secures a fresh Linux VPS without locking you out. SSH hardening with key-only login after a confirmed second login, ufw or firewalld firewall, fail2ban, unattended security upgrades, swap, time sync and safe sysctl. Ubuntu, Debian, Rocky, AlmaLinux, CentOS Stream, Fedora. Dry run and full undo.

## Website

https://velordp.cloud/harden.sh

## Topics (20 of 20)

linux, server-hardening, security, ssh, ssh-hardening, fail2ban, ufw,
firewall, firewalld, ubuntu, debian, rocky-linux, almalinux, vps, devops,
sysadmin, bash, hardening, cybersecurity, unattended-upgrades

## Apply with gh

```bash
gh repo edit sexfrance/linux-server-hardening \
  --description "velo-harden: a free one-line script that secures a fresh Linux VPS without locking you out. SSH hardening with key-only login after a confirmed second login, ufw or firewalld firewall, fail2ban, unattended security upgrades, swap, time sync and safe sysctl. Ubuntu, Debian, Rocky, AlmaLinux, CentOS Stream, Fedora. Dry run and full undo." \
  --homepage "https://velordp.cloud/harden.sh" \
  --add-topic linux,server-hardening,security,ssh,ssh-hardening,fail2ban,ufw,firewall,firewalld,ubuntu \
  --add-topic debian,rocky-linux,almalinux,vps,devops,sysadmin,bash,hardening,cybersecurity,unattended-upgrades
```
