#!/bin/bash
# Runtime init for the non-privileged HestiaCP container.
# No systemd: start the services from their unit files via the
# docker-systemctl-replacement (systemctl3.py), then keep PID 1 alive.
set -uo pipefail

HEBIN=/usr/local/hestia/bin
CF=/usr/local/hestia/conf/hestia.conf

# --- graceful shutdown ------------------------------------------------------
# `docker stop` sends SIGTERM to tini, which forwards it to this script. Stop
# the services in order - front ends first, then the databases - so MariaDB
# and PostgreSQL shut down cleanly instead of being SIGKILLed with the
# container (which meant crash recovery on every start and a stale
# postmaster.pid). Installed early so a stop during start-up is handled too.
# Give the container enough time to finish: `stop_grace_period: 1m` in compose
# or `docker stop -t 60` (Docker's default is only 10s).
svc_known() { printf '%s\n' "${KNOWN_UNITS:-}" | grep -qx "$1.service"; }
shutdown() {
  trap '' TERM INT
  echo "[entrypoint] stopping services..."
  # stop the log tail first: the bare `wait`s below wait for ALL children
  [ -n "${TAIL_PID:-}" ] && kill "$TAIL_PID" 2>/dev/null
  # 1) everything that talks to the databases, in parallel
  for s in hestia nginx apache2 ${PHPFPM:-} vsftpd dovecot exim4 named cron; do
    svc_known "$s" || continue
    /usr/bin/systemctl3.py stop "$s" >/dev/null 2>&1 &
  done
  pkill -x sshd 2>/dev/null
  wait
  # 2) the databases, each with its own clean-shutdown command
  if command -v pg_ctlcluster >/dev/null 2>&1; then
    for v in $(ls /var/lib/postgresql 2>/dev/null | grep -E '^[0-9]+$'); do
      [ -d "/etc/postgresql/$v/main" ] || continue
      pg_ctlcluster "$v" main stop -m fast >/dev/null 2>&1 \
        && echo "[entrypoint] postgresql $v stopped cleanly" &
    done
  fi
  if pgrep -x mariadbd >/dev/null 2>&1; then
    mariadb-admin shutdown >/dev/null 2>&1 \
      || /usr/bin/systemctl3.py stop mariadb >/dev/null 2>&1
    for _ in $(seq 1 45); do pgrep -x mariadbd >/dev/null 2>&1 || break; sleep 1; done
    pgrep -x mariadbd >/dev/null 2>&1 \
      && echo "[entrypoint] WARN: mariadb still running at exit" \
      || echo "[entrypoint] mariadb stopped cleanly"
  fi
  wait
  echo "[entrypoint] stopped."
  exit 0
}
trap shutdown TERM INT

# Ensure the systemctl shim is in place (apt upgrades during build can restore
# the real binary).
if [ ! -L /usr/bin/systemctl ]; then
  rm -f /usr/bin/systemctl
  ln -s /usr/bin/systemctl.sh /usr/bin/systemctl
fi
touch /var/log/auth.log 2>/dev/null || true

# --- seed persisted data on first run --------------------------------------
# These paths are bind-mounted from the host (${APP_DATA_DIR}) and start empty.
# Copy the image's installed defaults in once so MariaDB/HestiaCP have their
# initial state; on later starts the dirs are already populated and we skip.
seed() {
  local target="$1" src="$2"
  if [ -d "$src" ] && [ -z "$(ls -A "$target" 2>/dev/null)" ]; then
    echo "[entrypoint] seeding $target from image defaults"
    mkdir -p "$target"
    cp -a "$src/." "$target/" 2>/dev/null || true
  fi
}
seed /var/lib/mysql         /opt/seed/mysql
seed /var/lib/postgresql    /opt/seed/postgresql
seed /usr/local/hestia/data /opt/seed/hestia-data
seed /usr/local/hestia/conf /opt/seed/hestia-conf
seed /home                  /opt/seed/home
mkdir -p /backup
chown -R mysql:mysql /var/lib/mysql 2>/dev/null || true
chown -R postgres:postgres /var/lib/postgresql 2>/dev/null || true

# Nothing is running yet, so any postmaster.pid in the persisted data dir is a
# leftover from a container that was killed. PIDs are reused across container
# lifetimes, so PostgreSQL can mistake it for a live server and refuse to start.
rm -f /var/lib/postgresql/*/main/postmaster.pid 2>/dev/null || true

# The installer's one-shot "add a web domain for the hostname + Let's Encrypt"
# job makes no sense in a container (removed at build; belt and braces here).
rm -f /etc/cron.d/hestia-ssl 2>/dev/null || true

# --- match the persisted config to the subsystems in THIS image -------------
# hestia.conf lives in the persisted conf volume and records which mail / DNS /
# FTP daemons the panel manages. When the data was created by a different
# variant (full <-> web) those entries no longer match what is installed: the
# panel would offer mail/DNS/FTP it can't serve and every rebuild would error.
# Take these keys from the image's own config. Nothing is deleted - mail
# domains, zones and FTP accounts stay in the data and come back with the full
# variant.
SEED_CF=/opt/seed/hestia-conf/hestia.conf
if [ -f "$SEED_CF" ] && [ -f "$CF" ]; then
  for key in MAIL_SYSTEM IMAP_SYSTEM ANTISPAM_SYSTEM ANTIVIRUS_SYSTEM DNS_SYSTEM FTP_SYSTEM; do
    want="$(sed -n "s/^$key='\(.*\)'\$/\1/p" "$SEED_CF" | head -1)"
    have="$(sed -n "s/^$key='\(.*\)'\$/\1/p" "$CF" | head -1)"
    [ "$want" = "$have" ] && continue
    if grep -q "^$key=" "$CF"; then
      sed -i "s|^$key=.*|$key='$want'|" "$CF"
    else
      echo "$key='$want'" >> "$CF"
    fi
    echo "[entrypoint] $key: '${have}' -> '${want}' (matching this image)"
  done
fi

# --- admin password: in place BEFORE the panel starts ----------------------
# /etc/shadow belongs to the image, where admin is locked (the build-time
# placeholder is never valid). The real hash lives in the persisted user.conf
# (MD5='...'); put it back first thing, so there is no window in which the
# panel is up with anything but the real password.
# (Hestia's CLI logs every action to /usr/local/hestia/log -> /var/log/hestia,
# which the build strips; without it v-change-user-password reports failure.)
mkdir -p /var/log/hestia
ADMIN_UC=/usr/local/hestia/data/users/admin/user.conf
admin_hash() { sed -n "s/^MD5='\(.*\)'\$/\1/p" "$ADMIN_UC" 2>/dev/null | head -1; }
PW_SENTINEL=/usr/local/hestia/data/.admin-password-set
if id admin >/dev/null 2>&1 && [ -f "$ADMIN_UC" ]; then
  H="$(admin_hash)"
  [ -n "$H" ] && usermod -p "$H" admin 2>/dev/null
  # First run (no sentinel): set the password from APP_PASSWORD (Umbrel) /
  # HESTIA_ADMIN_PASSWORD. Once only, so a password you later change in the
  # panel is never overwritten. With neither set, a random one is generated and
  # printed here - unless the persisted data already holds a password of your
  # own (anything other than "locked" or the old images' placeholder).
  if [ ! -f "$PW_SENTINEL" ]; then
    ADMIN_PW="${HESTIA_ADMIN_PASSWORD:-${APP_PASSWORD:-}}"
    GENERATED=""
    if [ -z "$ADMIN_PW" ]; then
      case "$H" in
        ''|'!'*|'*'*) GENERATED=1 ;;
        *) "$HEBIN/v-check-user-password" admin changeme >/dev/null 2>&1 && GENERATED=1 ;;
      esac
      [ -n "$GENERATED" ] && ADMIN_PW="$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 20)"
    fi
    if [ -z "$ADMIN_PW" ]; then
      touch "$PW_SENTINEL"     # user-managed password already in the data
    else
      for _ in 1 2 3 4 5; do
        if "$HEBIN/v-change-user-password" admin "$ADMIN_PW" >/dev/null 2>&1; then
          touch "$PW_SENTINEL"
          if [ -n "$GENERATED" ]; then
            echo "[entrypoint] no APP_PASSWORD / HESTIA_ADMIN_PASSWORD set - generated admin password: $ADMIN_PW"
          else
            echo "[entrypoint] admin password initialised"
          fi
          break
        fi
        sleep 2
      done
      [ -f "$PW_SENTINEL" ] || echo "[entrypoint] WARN: could not set the admin password; admin stays locked (will retry on next start)"
    fi
    unset ADMIN_PW
  fi
fi

# The panel PHP (hestia-php runs as hestiaweb) must be able to write its session
# files; on the bind-mounted data dir the sessions dir comes back root-owned, so
# fix it or logins fail with "session_start ... Permission denied".
SESS=/usr/local/hestia/data/sessions
mkdir -p "$SESS"
chown hestiaweb:hestiaweb "$SESS" 2>/dev/null || chown admin:admin "$SESS" 2>/dev/null || true
chmod 770 "$SESS" 2>/dev/null || true

# Recreate the runtime dirs the build stripped (rm -rf /var/log/* keeps the
# image small) BEFORE starting any service: nginx/apache/the panel refuse to
# start without their log dir ("could not open error log file ... No such file
# or directory"), PostgreSQL can't start if it can't write its own log, and the
# web vhost include dirs must exist or a domain restart fails.
mkdir -p /var/log/nginx/domains /var/log/apache2/domains /var/log/hestia \
         /var/log/php /var/log/mysql /var/log/postgresql /var/log/exim4 /run/nginx \
         /etc/apache2/conf.d/domains /etc/nginx/conf.d/domains 2>/dev/null || true
chown -R www-data:www-data /var/log/nginx /var/log/apache2 2>/dev/null || true
# pg_ctlcluster / mariadbd / exim drop privileges and write their logs as these
# users; without a writable log dir the service fails to start (e.g. exim4
# shows as stopped in the panel).
chown postgres:postgres        /var/log/postgresql 2>/dev/null || true
chown mysql:mysql              /var/log/mysql 2>/dev/null || true
chown Debian-exim:Debian-exim  /var/log/exim4 2>/dev/null || true

# The mail queue should be persisted (bind-mount /var/spool/exim4): recreate
# exim's spool layout and ownership on the (possibly empty) mount, or exim
# refuses to accept mail. Harmless when mail isn't built into the image.
if id Debian-exim >/dev/null 2>&1; then
  mkdir -p /var/spool/exim4/input /var/spool/exim4/msglog /var/spool/exim4/db 2>/dev/null || true
  chown -R Debian-exim:Debian-exim /var/spool/exim4 2>/dev/null || true
  chmod 750 /var/spool/exim4 2>/dev/null || true
fi

# FTP passive mode behind NAT: vsftpd advertises the container IP by default,
# which LAN clients can't reach. If FTP_PASV_ADDRESS is set (host LAN IP or
# hostname), advertise that instead.
if [ -n "${FTP_PASV_ADDRESS:-}" ] && [ -f /etc/vsftpd.conf ]; then
  sed -i '/^pasv_address=/d;/^pasv_addr_resolve=/d' /etc/vsftpd.conf
  printf '%s\n' "pasv_address=$FTP_PASV_ADDRESS" 'pasv_addr_resolve=YES' >> /etc/vsftpd.conf
  echo "[entrypoint] vsftpd passive address set to $FTP_PASV_ADDRESS"
fi

# --- sshd (required by the File Manager) -----------------------------------
# HestiaCP's File Manager and SSH-access shells talk to the box over SFTP/SSH on
# 127.0.0.1, so sshd must run for the File Manager to list files at all. It
# listens on :22, but that port is NOT published by default, so it's only
# reachable inside the container (and by the panel) unless you map it. Key-only,
# no passwords. To allow EXTERNAL SSH: publish :22 (add `-p 2222:22` or a ports
# entry) and add your key via the panel (per-user) or SSH_AUTHORIZED_KEYS (root).
mkdir -p /run/sshd /etc/ssh/sshd_config.d
printf 'PasswordAuthentication no\nPermitRootLogin prohibit-password\n' \
  > /etc/ssh/sshd_config.d/99-hestia.conf
if [ -n "${SSH_AUTHORIZED_KEYS:-}" ]; then
  mkdir -p /root/.ssh; chmod 700 /root/.ssh
  printf '%s\n' "$SSH_AUTHORIZED_KEYS" >> /root/.ssh/authorized_keys   # one key, or several newline-separated
  sort -u /root/.ssh/authorized_keys -o /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys
fi
ssh-keygen -A >/dev/null 2>&1 || true   # host keys (regenerated each start unless /etc/ssh is persisted)
pkill -x sshd 2>/dev/null || true
/usr/sbin/sshd && echo "[entrypoint] sshd up (File Manager / SFTP on :22)" \
  || echo "[entrypoint] WARN: sshd failed to start (File Manager will be empty)"

# --- APCu size (optional) ---------------------------------------------------
# HestiaCP installs the APCu extension with every PHP version, at PHP's default
# of 32M of shared memory. That one segment is shared by every site running on
# the same PHP version, so a few WordPress object caches fill it quickly. Set
# PHP_APCU_SHM_SIZE (e.g. 128M) to raise it. /etc/php is not persisted, so the
# file is written on every start and covers every installed PHP version,
# including ones added in the panel later (after the next restart).
# NB: APCu is not isolated between sites: use it only when you trust every
# site on the box, and give each WordPress its own WP_CACHE_KEY_SALT.
if [ -n "${PHP_APCU_SHM_SIZE:-}" ]; then
  if printf '%s' "$PHP_APCU_SHM_SIZE" | grep -qE '^[1-9][0-9]*[MG]$'; then
    for d in /etc/php/*/fpm/conf.d; do
      [ -d "$d" ] && printf 'apc.shm_size=%s\n' "$PHP_APCU_SHM_SIZE" > "$d/99-apcu-size.ini"
    done
    echo "[entrypoint] APCu shared memory set to $PHP_APCU_SHM_SIZE"
  else
    echo "[entrypoint] WARN: ignoring PHP_APCU_SHM_SIZE='$PHP_APCU_SHM_SIZE' (expected e.g. 128M or 1G)"
  fi
fi

# Detect the installed PHP-FPM unit (version-agnostic, e.g. php8.3-fpm).
PHPFPM="$(ls /lib/systemd/system/ 2>/dev/null | grep -oE 'php[0-9.]+-fpm\.service' | head -1 | sed 's/\.service$//')"

echo "[entrypoint] starting services (php-fpm unit: ${PHPFPM:-none})..."
# cron + data backends first, then mail/DNS/FTP, then the panel. The unit
# check below skips anything not built into the image. bind9 ships its unit
# as named.service on Debian (bind9.service is just an alias).
#
# Ask systemctl3.py which units actually exist rather than probing fixed paths:
# its unit search covers more dirs than /lib + /etc/systemd (e.g. the panel's
# own hestia.service lives elsewhere), so a path probe wrongly skips real units.
KNOWN_UNITS="$(/usr/bin/systemctl3.py list-unit-files 2>/dev/null | awk '{print $1}')"
# nginx/apache2 are started LATER, after the system IP is registered and the
# vhost configs are rebuilt onto it - a container's IP changes across recreates,
# and starting the web servers against the stale seeded config makes them fail
# to bind ("could not bind to address <oldip>").
for svc in cron mariadb ${PHPFPM:-} exim4 dovecot named vsftpd hestia; do
  [ -n "$svc" ] || continue
  # skip units this build doesn't include (don't WARN on absent optionals)
  printf '%s\n' "$KNOWN_UNITS" | grep -qx "$svc.service" || continue
  if /usr/bin/systemctl3.py start "$svc" >/dev/null 2>&1; then
    echo "[entrypoint] started $svc"
  else
    echo "[entrypoint] WARN: could not start $svc (continuing)"
  fi
done

# --- MariaDB: bring system tables up to this image's server version --------
# The image's MariaDB moves forward with HestiaCP releases (e.g. 11.4 -> 12.3)
# while /var/lib/mysql is persisted. mariadb-upgrade is what the package runs
# after a server upgrade; it is a no-op (milliseconds) when already current.
if command -v mariadb-upgrade >/dev/null 2>&1; then
  for _ in $(seq 1 30); do mariadb -e 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
  MU="$(mariadb-upgrade 2>&1)"; MU_RC=$?
  if [ "$MU_RC" != 0 ]; then
    echo "[entrypoint] WARN: mariadb-upgrade failed: $(printf '%s' "$MU" | tail -1)"
  elif ! printf '%s' "$MU" | grep -q 'no need to run'; then
    echo "[entrypoint] MariaDB system tables upgraded to $(mariadb -N -e 'SELECT VERSION()' 2>/dev/null)"
  fi
fi

# --- PostgreSQL cluster + DB-host registration -----------------------------
# Debian's postgresql.service is just a wrapper that, under systemd, pulls in
# the versioned postgresql@<ver>-main unit; the systemctl shim can't, so the
# real cluster never comes up. Start it directly with pg_ctlcluster (no systemd
# needed). The cluster version is taken from the persisted data dir.
if command -v pg_ctlcluster >/dev/null 2>&1; then
  for PGVER in $(ls /var/lib/postgresql 2>/dev/null | grep -E '^[0-9]+$' | sort -n); do
    if [ -d "/etc/postgresql/$PGVER/main" ]; then
      pg_ctlcluster "$PGVER" main start >/dev/null 2>&1 \
        && echo "[entrypoint] started postgresql $PGVER" \
        || echo "[entrypoint] WARN: postgresql $PGVER start failed (continuing)"
    else
      echo "[entrypoint] WARN: the PostgreSQL data in /var/lib/postgresql/$PGVER was created by PostgreSQL $PGVER, but this image ships $(ls /etc/postgresql 2>/dev/null | tr '\n' ' ')- PostgreSQL is NOT running. Use an image with PostgreSQL $PGVER, or migrate the data (pg_upgrade / dump + restore)."
    fi
  done
fi

# The installer registers the localhost MariaDB/PostgreSQL "database hosts"
# (what populates the panel's Add-Database host dropdown) by calling
# v-add-database-host, but that only works when the DB server is reachable -
# which it is NOT during `docker build` (no running services). So we (re)do it
# here at runtime, once, when the servers are actually up. Idempotent: guarded
# by the per-type conf the command writes, so a host you later edit is left be.

# MariaDB: root credentials are in /root/.my.cnf (set by the installer).
if [ ! -s /usr/local/hestia/conf/mysql.conf ]; then
  MPASS="$(sed -n 's/^[[:space:]]*password[[:space:]]*=[[:space:]]*//p' /root/.my.cnf 2>/dev/null | head -1 | tr -d '"')"
  for _ in $(seq 1 20); do mariadb -e 'SELECT 1' >/dev/null 2>&1 && break; sleep 2; done
  if [ -n "$MPASS" ] && "$HEBIN/v-add-database-host" mysql localhost root "$MPASS" >/dev/null 2>&1; then
    echo "[entrypoint] registered MariaDB database host"
  else
    echo "[entrypoint] WARN: MariaDB database host not registered"
  fi
fi

# PostgreSQL: the install never set the postgres SQL password (server was down
# at build), so set a fresh one now via local peer auth, then register the host
# with that password (v-add-database-host writes it into pgsql.conf).
if [ ! -s /usr/local/hestia/conf/pgsql.conf ] && command -v psql >/dev/null 2>&1 \
   && [ -n "${PGVER:-}" ]; then
  for _ in $(seq 1 20); do su -s /bin/sh postgres -c 'psql -tAc "SELECT 1"' >/dev/null 2>&1 && break; sleep 2; done
  PPASS="$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 24)"
  if [ -n "$PPASS" ] \
     && su -s /bin/sh postgres -c "psql -c \"ALTER USER postgres PASSWORD '$PPASS'\"" >/dev/null 2>&1 \
     && "$HEBIN/v-add-database-host" pgsql localhost postgres "$PPASS" >/dev/null 2>&1; then
    echo "[entrypoint] registered PostgreSQL database host"
  else
    echo "[entrypoint] WARN: PostgreSQL database host not registered (continuing)"
  fi
fi

# Wait for the panel (hestia-nginx, port 8083) to be listening before running
# HestiaCP config commands. nginx/apache (port 80) are started later, after the
# IP fix below, so we only gate on the panel here.
echo "[entrypoint] waiting for panel..."
for _ in $(seq 1 60); do
  curl -k -s -o /dev/null https://localhost:8083/ 2>/dev/null && break
  sleep 2
done

# --- relax CSRF origin/port heuristic for reverse-proxy use ----------------
# Behind Umbrel's app_proxy the panel's external port (e.g. 8084) never matches
# its internal SERVER_PORT (8083), so HestiaCP's origin/port CSRF check
# (web/inc/prevent_csrf.php) always falls to the strictest case and blocks login
# with "Potential CSRF use detected". Force POLICY_CSRF_STRICTNESS=0 (the
# per-session form token still protects requests) - done every boot so existing
# installs are fixed on restart, not only fresh ones.
if [ -f "$CF" ] && ! grep -q "POLICY_CSRF_STRICTNESS='0'" "$CF"; then
  if grep -q POLICY_CSRF_STRICTNESS "$CF"; then
    sed -i "s/POLICY_CSRF_STRICTNESS=.*/POLICY_CSRF_STRICTNESS='0'/" "$CF"
  else
    echo "POLICY_CSRF_STRICTNESS='0'" >> "$CF"
  fi
  echo "[entrypoint] set POLICY_CSRF_STRICTNESS=0 (reverse-proxy CSRF heuristic)"
fi

# --- ensure web-stack runtime dirs ----------------------------------------
# /var/log is an ephemeral image layer (our build cleans it) and HestiaCP needs
# these to exist before it can register an IP or add a web domain.
mkdir -p /etc/apache2/conf.d/domains /etc/nginx/conf.d/domains \
         /var/log/apache2/domains /var/log/nginx/domains

# --- register the container's current IP with HestiaCP ---------------------
# HestiaCP binds web vhosts to a system IP, and a container's IP can change
# across recreates. Register the current IP (so domains can be created at all),
# and if it changed, repoint existing domains and drop the stale IP.
CUR_IP="$(hostname -i 2>/dev/null | awk '{print $1}')"
if [ -n "$CUR_IP" ] && [ -d /usr/local/hestia/data ]; then
  mkdir -p /usr/local/hestia/data/ips
  # The IP record in persisted data can survive a container recreation while
  # /etc does not. When the container comes back with the SAME IP, the record
  # makes the add-loop below a no-op, so the per-IP nginx/apache listener
  # configs (/etc/{nginx,apache2}/conf.d/<ip>.conf - apache's "Listen
  # <ip>:8080" lives there) are never regenerated: apache stays on its
  # defaults and every hosted site 502s behind the nginx proxy. If the
  # configs are missing, drop the stale record so v-add-sys-ip recreates
  # everything from templates.
  if [ -e "/usr/local/hestia/data/ips/$CUR_IP" ]; then
    NEED_REGEN=""
    [ -d /etc/nginx ]   && [ ! -e "/etc/nginx/conf.d/$CUR_IP.conf" ]   && NEED_REGEN=1
    [ -d /etc/apache2 ] && [ ! -e "/etc/apache2/conf.d/$CUR_IP.conf" ] && NEED_REGEN=1
    if [ -n "$NEED_REGEN" ]; then
      echo "[entrypoint] per-IP web configs missing for $CUR_IP - regenerating"
      rm -f "/usr/local/hestia/data/ips/$CUR_IP"
    fi
  fi
  for _ in 1 2 3 4 5; do
    [ -e "/usr/local/hestia/data/ips/$CUR_IP" ] && break
    "$HEBIN/v-add-sys-ip" "$CUR_IP" 255.255.0.0 eth0 admin >/dev/null 2>&1
    [ -e "/usr/local/hestia/data/ips/$CUR_IP" ] && { echo "[entrypoint] registered system IP $CUR_IP"; break; }
    sleep 3
  done
  # Drop any stale (non-current) system IPs from a previous container
  # incarnation. Their baked apache/nginx listen configs would make the web
  # stack fail to bind ("could not bind to address <oldip>"). Remove the listen
  # configs and the ips entry directly (v-delete-sys-ip deadlocks while a domain
  # still references the IP), BEFORE repointing so the stack can come up on the
  # current IP.
  for ip in $(ls /usr/local/hestia/data/ips/ 2>/dev/null | grep -vx "$CUR_IP"); do
    echo "[entrypoint] removing stale system IP $ip"
    rm -f "/etc/apache2/conf.d/$ip.conf" "/etc/nginx/conf.d/$ip.conf" \
          "/usr/local/hestia/data/ips/$ip"
  done
  # Repoint persisted web domains bound to a previous container IP by editing
  # Hestia's data files directly, BEFORE the rebuild below. The polite route
  # doesn't work here: v-change-web-domain-ip refuses to move a domain off an
  # IP that is no longer registered, and v-rebuild-user then SKIPS any domain
  # whose IP isn't a system IP - so the domain's nginx/apache vhost never gets
  # regenerated and the hosted site silently serves the default page.
  STALE_IPS="$(grep -rhoE "IP='([0-9]{1,3}\.){3}[0-9]{1,3}'" \
                 /usr/local/hestia/data/users/*/web.conf 2>/dev/null \
               | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u | grep -vx "$CUR_IP")"
  for OLDIP in $STALE_IPS; do
    echo "[entrypoint] repointing web data from stale IP $OLDIP -> $CUR_IP"
    grep -rlF "$OLDIP" /usr/local/hestia/data/users /home/*/conf 2>/dev/null \
      | xargs -r sed -i "s/$OLDIP/$CUR_IP/g"
  done
fi

# --- HestiaCP upgrade: migrate persisted data to this image's version -------
# The image ships a new HestiaCP, but data/ and conf/ are persisted volumes
# seeded once - so the migrations a normal `apt upgrade` runs from the
# package's postinst would never touch them. When the version recorded in the
# persisted hestia.conf is older than the installed package, run that same
# routine here (HestiaCP's own func/upgrade.sh): health check + config repair,
# data-format updates, every version script between the two versions, template
# refresh and user rebuild as those scripts request, then record the version.
# Left out are the postinst steps that only refresh files which are already
# current in a freshly built image (composer deps, phpMyAdmin, File Manager,
# webmail). Configs and templates are backed up first, with the log, under
# /backup/hestia-upgrade/. If it fails, VERSION is left untouched and the
# upgrade is retried on the next start.
hestia_upgrade() {
  local img_ver data_ver
  img_ver="$(dpkg-query -W -f='${Version}' hestia 2>/dev/null | sed -E 's/-[0-9]{1,}\+[a-z0-9\.]{1,}//')"
  data_ver="$(sed -n "s/^VERSION='\(.*\)'\$/\1/p" "$CF" 2>/dev/null | head -1)"
  [ -n "$img_ver" ] && [ -n "$data_ver" ] || return 0
  [ "$img_ver" = "$data_ver" ] && return 0
  if [ "$(printf '%s\n%s\n' "$data_ver" "$img_ver" | sort -V | tail -1)" != "$img_ver" ]; then
    echo "[entrypoint] WARN: data is from HestiaCP $data_ver, newer than this image ($img_ver); downgrades are not supported - leaving data as is"
    return 0
  fi
  echo "[entrypoint] upgrading HestiaCP data $data_ver -> $img_ver ..."
  (
    set +u; set +o pipefail
    # shellcheck disable=SC1091
    source /etc/hestiacp/hestia.conf
    source "$HESTIA/func/main.sh"
    source "$HESTIA/func/upgrade.sh"
    source_conf "$HESTIA/conf/hestia.conf"
    new_version="$img_ver"
    HESTIA_BACKUP="/backup/hestia-upgrade/${data_ver}-to-${img_ver}-$(date +%Y%m%d%H%M)"
    is_debug_build
    detect_os
    prepare_upgrade_config
    upgrade_init_backup
    upgrade_init_logging
    {
      upgrade_start_backup
      upgrade_health_check
      upgrade_replace_default_config
      upgrade_refresh_config
      upgrade_start_routine
      source_conf "$HESTIA_BACKUP/upgrade.conf"
      upgrade_rebuild_web_templates
      upgrade_rebuild_mail_templates
      upgrade_rebuild_dns_templates
      update_whitelabel_logo
    } >> "$LOG" 2>&1
    upgrade_set_version "$new_version"
    upgrade_set_branch "$new_version"
    upgrade_rebuild_users >> "$LOG" 2>&1
    upgrade_send_notification_to_panel >> "$LOG" 2>&1
    echo "[entrypoint] upgrade log: $LOG"
  ) </dev/null
  data_ver="$(sed -n "s/^VERSION='\(.*\)'\$/\1/p" "$CF" 2>/dev/null | head -1)"
  if [ "$data_ver" = "$img_ver" ]; then
    echo "[entrypoint] HestiaCP data upgraded to $img_ver"
  else
    echo "[entrypoint] WARN: HestiaCP upgrade did not complete (data still at $data_ver); see /backup/hestia-upgrade/ - will retry on next start"
  fi
}
hestia_upgrade

# --- regenerate /etc configs from persisted Hestia data --------------------
# /etc is NOT a persisted volume (only Hestia data/conf, /home and mysql are).
# The actual nginx/apache vhosts and php-fpm pool configs live under /etc and
# are generated *from* that persisted data. So on every container (re)create the
# /etc tree is the bare image layer with no user-domain configs  -  hosted sites
# would 503 (missing vhost AND missing php-fpm pool socket) until rebuilt.
# Rebuild every user's configs from the persisted data, then reload the web
# stack once. This is also what guarantees each domain's php-fpm pool socket
# exists (otherwise php-fpm, started above before these pools are written, never
# creates them).
if [ -d /usr/local/hestia/data/users ]; then
  for u in $(ls /usr/local/hestia/data/users 2>/dev/null); do
    echo "[entrypoint] rebuilding Hestia configs for: $u"
    "$HEBIN/v-rebuild-user" "$u" no >/dev/null 2>&1 \
      || echo "[entrypoint] WARN: rebuild failed for $u"
    # v-rebuild-user only rebuilds domains when it had to CREATE the system
    # user (rebuild_user_conf gates on create_user=yes). "admin" is baked
    # into the image's /etc/passwd, so admin-owned web/mail/DNS state would
    # never get its /etc configs regenerated on a fresh container - rebuild
    # explicitly. Mail/DNS rebuilds are skipped cleanly when that subsystem
    # isn't configured in hestia.conf.
    "$HEBIN/v-rebuild-web-domains" "$u" no >/dev/null 2>&1 \
      || echo "[entrypoint] WARN: web-domain rebuild failed for $u"
    # Cron jobs: the per-user crontab lives in /var/spool/cron, which is not
    # persisted, and v-rebuild-user does not write it back. Without this a
    # recreated container silently stops running every user's cron jobs
    # (seen on a production box, 2026-12-18: the panel still listed the job).
    if grep -qE "^CRON_SYSTEM='.+'" /usr/local/hestia/conf/hestia.conf 2>/dev/null; then
      "$HEBIN/v-rebuild-cron-jobs" "$u" no >/dev/null 2>&1 \
        || echo "[entrypoint] WARN: cron rebuild failed for $u"
    fi
    if grep -qE "^MAIL_SYSTEM='.+'" /usr/local/hestia/conf/hestia.conf 2>/dev/null; then
      "$HEBIN/v-rebuild-mail-domains" "$u" >/dev/null 2>&1 \
        || echo "[entrypoint] WARN: mail-domain rebuild failed for $u"
    fi
    if grep -qE "^DNS_SYSTEM='.+'" /usr/local/hestia/conf/hestia.conf 2>/dev/null; then
      "$HEBIN/v-rebuild-dns-domains" "$u" no >/dev/null 2>&1 \
        || echo "[entrypoint] WARN: dns-domain rebuild failed for $u"
    fi
  done

  # Reload the mail/DNS daemons once after the rebuilds so regenerated /etc
  # configs (DKIM, per-domain filters, zones) are actually in effect.
  for s in exim4 dovecot named; do
    printf '%s\n' "$KNOWN_UNITS" | grep -qx "$s.service" || continue
    /usr/bin/systemctl.sh restart "$s" >/dev/null 2>&1 || true
  done

  # Belt-and-suspenders: after a container IP change, v-rebuild-user can leave a
  # generated vhost still listening on the previous IP (its repoint errors out on
  # the missing mail domain / a failed restart), and nginx then refuses to bind
  # the dead address. Rewrite any non-current listen IP found in the GENERATED
  # vhost configs to the current IP - scoped to /home/*/conf and the per-user
  # data only, never the shared includes (e.g. cloudflare.inc's real-ip ranges).
  if [ -n "${CUR_IP:-}" ]; then
    STALE_IPS="$(grep -rhoE 'listen[[:space:]]+([0-9]{1,3}\.){3}[0-9]{1,3}' \
                   /home/*/conf 2>/dev/null \
                 | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u | grep -vx "$CUR_IP")"
    for OLDIP in $STALE_IPS; do
      echo "[entrypoint] rewriting stale vhost IP $OLDIP -> $CUR_IP"
      grep -rlF "$OLDIP" /home/*/conf /usr/local/hestia/data/users 2>/dev/null \
        | xargs -r sed -i "s/$OLDIP/$CUR_IP/g"
    done
  fi

  # Now start the web servers (held back from the early service loop until the
  # configs are correct for the current IP), plus reload php-fpm for its pools.
  for s in nginx apache2 ${PHPFPM:-}; do
    [ -n "$s" ] || continue
    printf '%s\n' "$KNOWN_UNITS" | grep -qx "$s.service" || continue
    /usr/bin/systemctl.sh restart "$s" >/dev/null 2>&1 \
      || /usr/bin/systemctl3.py start "$s" >/dev/null 2>&1 || true
  done

  # Verify nginx really serves the hosted-site port on the current IP - the
  # rebuilds above fire their own service restarts, and a racing restart can
  # leave nginx dead with its ports half-held (hosted sites then 000 while the
  # panel looks fine). Kill any leftovers and start it fresh until it answers.
  if [ -n "${CUR_IP:-}" ]; then
    for _ in 1 2 3 4 5; do
      if curl -s -o /dev/null --max-time 5 "http://$CUR_IP:80/"; then
        echo "[entrypoint] web server answering on $CUR_IP:80"
        break
      fi
      echo "[entrypoint] web server not answering on :80 yet, (re)starting nginx"
      pkill -x nginx 2>/dev/null; sleep 2
      /usr/bin/systemctl3.py start nginx >/dev/null 2>&1 || true
      sleep 3
    done
  fi
fi

# Quick readiness check on the panel.
for _ in $(seq 1 30); do
  code="$(curl -k -s -o /dev/null -w '%{http_code}' https://localhost:8083/ 2>/dev/null || echo 000)"
  [ "$code" = "200" ] || [ "$code" = "302" ] && { echo "[entrypoint] panel ready on :8083 (HTTP $code)"; break; }
  sleep 2
done

echo "[entrypoint] up. Panel: https://<host>:8083"

# Keep the container alive and surface logs. tini (PID 1) reaps zombies and
# forwards SIGTERM here; `wait` (unlike a foreground tail) is interruptible, so
# the shutdown trap runs straight away.
tail -F \
  /var/log/hestia/*.log \
  /var/log/nginx/error.log \
  /dev/null 2>/dev/null &
TAIL_PID=$!
while kill -0 "$TAIL_PID" 2>/dev/null; do wait "$TAIL_PID"; done
shutdown
