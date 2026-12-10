# Contributing to velo-harden

Thank you for helping. velo-harden runs as root on other people's servers, so
the bar is simple: **a change must never lock anyone out, and it must be
undoable.** Everything below follows from that.

## Ground rules

1. **Never lock anyone out.** Anything that can cut off SSH (sshd settings,
   firewall rules, PAM, users) needs a check before it goes live and a way back
   that works even if the session dies. Use the existing safety net in the
   `ssh` step (`ssh_apply`) rather than writing a new one.
2. **Ask first, and default to the safe answer.** Every step explains what it
   does in a few plain sentences and asks with `ask_yn`. `--yes` takes the
   default answer, so the default must be safe without anyone watching.
3. **Every change goes through the helpers**, so `--dry-run` stays exact and
   `--undo` keeps working:
   - `do_cmd` for commands that change the system;
   - `write_file` for files (it backs up first and shows a diff in a dry run);
   - `pkg_install`, `svc_enable`, `fw_open_port` for packages, services and
     firewall rules;
   - `journal_add` for anything else that `--undo` must reverse, plus a case
     in `do_undo` and `undo_describe`.
4. **Idempotent.** Check the current state first; if a step is already done,
   say so with `already` and change nothing. Running the script twice must
   not add anything twice.
5. **Containers and VMs.** Test what the system allows (a writable
   `/proc/sys` entry, a running systemd) instead of assuming. Skip with a
   clear reason via `skipped`, never fail on something a container cannot do.
6. **Plain, calm English** in every message: what happens, what stays safe,
   how to undo. No blame, no alarm.
7. **No new dependencies** beyond what the supported systems ship or the step
   installs itself. Bash 4.4+, coreutils, awk, sed, grep.

## Checks before a pull request

```bash
bash -n velo-harden.sh
shellcheck -x velo-harden.sh tests/*.sh tests/e2e/*.sh
```

Both must be clean. CI runs them on every push.

## Tests

Never run the tests on a real server: they change the system on purpose.

**Smoke test** (any container, a few minutes each). Checks that `--dry-run`
changes no file under `/etc`, that `--yes` finishes without a problem, that a
second `--yes` changes nothing, and that `--undo` puts everything back:

```bash
docker run --rm -v "$PWD:/src:ro" debian:12 bash /src/tests/smoke.sh
docker run --rm -v "$PWD:/src:ro" rockylinux/rockylinux:9 bash /src/tests/smoke.sh
```

**End-to-end test** (privileged container with systemd). Drives the
interactive flow over real SSH sessions with `expect`: a full run with a new
user, keys only and a port change confirmed by a real second login, then
`--undo`, then an SSH change that is declined, one whose connection drops and
one whose script is killed with SIGKILL and rescued by the safety-net timer:

```bash
bash tests/e2e/run.sh debian:12
bash tests/e2e/run.sh ubuntu:24.04
bash tests/e2e/run.sh rockylinux/rockylinux:9
```

On Docker Desktop for Windows, run these from Git Bash; the scripts convert
the paths. Docker Desktop's kernel lacks nftables features that firewalld
needs, so on the RHEL-family images `run.sh` detects this and skips only the
firewall part of the test (velo-harden itself reports the same situation and
leaves firewalld off). On a host whose kernel has those features, the
firewall part runs as well; the test prints which case it found.

If you change a step, please run the smoke test on at least one Debian-family
and one RHEL-family image, and the end-to-end test if you touch the `ssh`,
`firewall` or `fail2ban` steps.

## Adding a step

1. Write `step_<name>()` next to the others, starting with `step_header`.
2. Add the name to `ALL_STEPS` and to `run_step`.
3. Detect "already done" first, explain, `ask_yn`, then change things only
   through the helpers above.
4. Add it to the tables in `README.md` (What it does, Files it touches) and to
   `CHANGELOG.md`.
5. Extend `tests/smoke.sh` (and `tests/e2e/check.sh` if it needs systemd).

## Supporting a new OS version

Add it to `detect_os`, to the README table and to the CI matrix, and run the
smoke test on it. Package names and service names are the usual surprises.

## Reporting a security problem

Please do not open a public issue for a security problem. Use GitHub's private
vulnerability reporting instead: the **Security** tab of the repository, then
**Report a vulnerability**.
