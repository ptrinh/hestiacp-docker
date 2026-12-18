# AGENTS.md — hestiacp-docker

Guidance for AI coding agents working in this repo.

## What this repo is
Builds a **non-privileged, multi-arch** HestiaCP Docker image
(`ghcr.io/ptrinh/hestiacp`) for use on Umbrel / homelab / arm64 boards.

## How it avoids privilege (don't regress this)
- No systemd. PID 1 is **tini**; `entrypoint.sh` starts services via SysV
  `service`.
- `/usr/bin/systemctl` is a **shim** (`src/systemctl.sh`) → SysV `service` for
  known daemons, else `systemctl3.py` (gdraheim docker-systemctl-replacement).
- HestiaCP installed with `--iptables no --fail2ban no --quota no` (the only
  privilege-requiring features). Re-enabling them requires `cap_add: NET_ADMIN`.
- Result must run with the **default** Docker cap set — never add
  `privileged: true`.

## Layout
- `Dockerfile` — debian:12-slim; image hygiene (no-recommends, doc/man/locale
  strip, same-layer clean); installs HestiaCP from the `release` branch (latest
  stable). Build args: `WITH_APACHE`, `WITH_MAIL`, `WITH_DNS`, `WITH_FTP`
  (default yes; all three "no" = the `-web` variant), `HESTIA_HOSTNAME/EMAIL`.
  The admin password is locked at build; the entrypoint sets the real one
  before the panel starts.
- `src/patch-hst-install.php` — re-links the systemctl shim after the
  installer's `apt upgrade` steps (which restore real systemd). Anchored on
  installer strings; update anchors if HestiaCP changes the installer.
- `src/entrypoint.sh` — runtime service start + keep-alive (PID1 work):
  admin password restore, subsystem reconcile (full <-> web), HestiaCP data
  upgrade (`hestia_upgrade`), SIGTERM trap that stops services in order.
  Per-user state under /etc and /var/spool is rebuilt from Hestia data on every
  start (web, mail, DNS, cron): anything a user owns outside the volumes needs
  a `v-rebuild-*` call here or it is lost on recreate.
  Also applies `PHP_APCU_SHM_SIZE` (writes `99-apcu-size.ini` for every PHP
  version on each start; `/etc/php` is not a volume).
- `tests/lifecycle.sh` — container-level checks run in CI for both variants
  (password lock, clean stop/start, no hostname domain, upgrade from an old
  image). `tests/e2e.sh` drives the panel like a browser (run by hand).
- `src/slim.sh` — opt-in RAM/CPU tuning + component removal.
- `.github/workflows/build.yml` — native amd64 + arm64 runners × {full, web}
  → multi-arch manifests on GHCR (`build-<run>`, `build-<run>-web`); weekly
  schedule + on push; then smoke + lifecycle tests.

## Gotchas
- Package versions come from the day's first build: CI passes `PKG_DATE`
  (UTC date) as a build arg placed before the first `apt` layer. Without it
  the GHA layer cache keeps serving the old install layers and "rebuild to
  update" does nothing. Don't move the ARG below the install steps.
- HestiaCP CLI isn't on PATH under non-login `docker exec` — call by absolute
  path `/usr/local/hestia/bin/...`.
- arm64 builds are QEMU-emulated in CI and slow (30–90 min).
- Cleanup must happen in the **same RUN layer** as the install, or the bytes
  persist in the layer.
- In-place auto-update cron (`v-update-sys-hestia-all`) is intentionally
  removed; update by rebuilding/pulling a new image.

## Related repo
Umbrel community app: https://github.com/ptrinh/umbrel-hestiacp
