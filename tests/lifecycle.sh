#!/usr/bin/env bash
# Container-level lifecycle test (plain docker, no panel UI). Run in CI for
# every variant; complements tests/e2e.sh, which drives the panel UI.
#
#   tests/lifecycle.sh <image> [<old-image>]
#
# Checks:
#   1. the image holds no usable admin password and no hostname-domain cron job
#   2. first start: the given admin password works, the placeholder doesn't
#   3. no web domain is created for the container hostname
#   4. `docker stop` shuts MariaDB + PostgreSQL down cleanly (no stale
#      postmaster.pid), and the next start needs no crash recovery
#   5. recreate on the same data: password + databases survive, placeholder
#      still rejected, still no hostname domain
#  5b. with no password given, a random one is generated, logged and works
#   6. (with <old-image>) upgrade: data created by an older image is migrated
#      to this image's HestiaCP version and the hosted site still answers
set -uo pipefail

IMAGE="${1:?usage: lifecycle.sh <image> [<old-image>]}"
OLD_IMAGE="${2:-}"
# extra `docker run` args for the image under test, e.g. to try a local
# entrypoint without rebuilding: EXTRA_RUN_ARGS="-v $PWD/src/entrypoint.sh:/usr/src/entrypoint.sh:ro"
EXTRA="${EXTRA_RUN_ARGS:-}"
PW="Lc-$(date +%s)-Pw9x"
PLACEHOLDER="changeme"
C=hestia-lc
V=hestia-lc
HB=/usr/local/hestia/bin
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  PASS: $*"; }
fail() { FAIL=$((FAIL+1)); echo "  FAIL: $*"; }
step() { echo; echo "== $* =="; }

vols() {  # $1 = volume prefix
  echo "-v $1-home:/home -v $1-mysql:/var/lib/mysql -v $1-pg:/var/lib/postgresql \
        -v $1-data:/usr/local/hestia/data -v $1-conf:/usr/local/hestia/conf -v $1-backup:/backup"
}
cleanup() {
  docker rm -f "$C" >/dev/null 2>&1
  for p in "$V" "$V-up"; do
    for s in home mysql pg data conf backup; do docker volume rm -f "$p-$s" >/dev/null 2>&1; done
  done
}
trap cleanup EXIT
cleanup

wait_up() {  # wait for the entrypoint to finish and the login UI to render
  local since="${1:-}"
  for i in $(seq 1 180); do
    if [ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" != "true" ]; then
      echo "container is not running"; docker logs --tail 60 "$C"; return 1
    fi
    if docker logs ${since:+--since "$since"} "$C" 2>&1 | grep -q '\[entrypoint\] up\.' \
       && docker exec "$C" curl -k -s https://localhost:8083/login/ | grep -q 'name="user"'; then
      return 0
    fi
    sleep 5
  done
  echo "timed out waiting for the panel"; docker logs --tail 80 "$C"; return 1
}
pw_ok() { docker exec "$C" "$HB/v-check-user-password" admin "$1" >/dev/null 2>&1; }
domains() { docker exec "$C" sh -c "for u in \$($HB/v-list-users list); do $HB/v-list-web-domains \$u plain; done" 2>/dev/null | awk '{print $1}'; }
site() { docker exec "$C" sh -c 'curl -s --max-time 10 -H "Host: lc.example.com" "http://$(hostname -i | awk "{print \$1}"):80/"' 2>/dev/null; }
conf_ver() { docker exec "$C" sed -n "s/^VERSION='\(.*\)'$/\1/p" /usr/local/hestia/conf/hestia.conf | head -1; }
pkg_ver()  { docker exec "$C" sh -c "dpkg-query -W -f='\${Version}' hestia" | sed -E 's/-[0-9]+\+[a-z0-9.]+//'; }

# ---------------------------------------------------------------------------
step "1. image at rest"
H="$(docker run --rm --entrypoint sh "$IMAGE" -c "grep '^admin:' /etc/shadow | cut -d: -f2")"
case "$H" in '!'*|'*'*) ok "admin is locked in the image's /etc/shadow" ;; *) fail "admin has a usable password hash in the image" ;; esac
H="$(docker run --rm --entrypoint sh "$IMAGE" -c "sed -n \"s/^MD5='\\(.*\\)'\$/\\1/p\" /opt/seed/hestia-data/users/admin/user.conf")"
case "$H" in '!'*|'*'*) ok "admin is locked in the seed data" ;; *) fail "seed user.conf holds a usable password hash" ;; esac
if docker run --rm --entrypoint sh "$IMAGE" -c 'test ! -e /etc/cron.d/hestia-ssl'; then
  ok "no hostname-domain (v-add-letsencrypt-host) cron job"; else fail "/etc/cron.d/hestia-ssl is still in the image"; fi

# ---------------------------------------------------------------------------
step "2. first start"
# shellcheck disable=SC2046
docker run -d --name "$C" -e HESTIA_ADMIN_PASSWORD="$PW" $(vols "$V") $EXTRA "$IMAGE" >/dev/null
# The placeholder must never be accepted, including while the panel is coming up.
early_bad=0
for i in $(seq 1 30); do pw_ok "$PLACEHOLDER" && early_bad=1; sleep 2; done
[ "$early_bad" = 0 ] && ok "placeholder password rejected throughout start-up" || fail "placeholder password was accepted during start-up"
wait_up || { fail "panel did not come up"; echo "RESULT: $PASS passed, $((FAIL)) failed"; exit 1; }
echo "  HestiaCP $(pkg_ver) (data: $(conf_ver))"
pw_ok "$PW" && ok "admin password from HESTIA_ADMIN_PASSWORD works" || fail "admin password was not applied"
L="$(docker logs "$C" 2>&1)"
echo "$L" | grep -q 'admin password initialised' && ok "entrypoint reports the password as set" || fail "entrypoint did not confirm the password"
echo "$L" | grep -q 'WARN: could not set the admin password' && fail "entrypoint warned about the admin password" || true
pw_ok "$PLACEHOLDER" && fail "placeholder password accepted" || ok "placeholder password rejected"
[ "$(conf_ver)" = "$(pkg_ver)" ] && ok "data version matches the package" || fail "data version $(conf_ver) != package $(pkg_ver)"

step "3. no hostname domain"
sleep 45   # the old cron job fired ~10s after cron started; give it ample time
D="$(domains)"
[ -z "$D" ] && ok "no web domains were created on start" || fail "unexpected web domain(s): $D"

# ---------------------------------------------------------------------------
step "4. clean stop / start"
docker exec "$C" mariadb -e "CREATE DATABASE lc; CREATE TABLE lc.t (i INT); INSERT INTO lc.t VALUES (42);" \
  && ok "MariaDB accepts writes" || fail "MariaDB write failed"
docker exec "$C" su -s /bin/sh postgres -c "psql -qc 'CREATE TABLE lc (i int); INSERT INTO lc VALUES (42);'" \
  && ok "PostgreSQL accepts writes" || fail "PostgreSQL write failed"
docker exec "$C" "$HB/v-add-user" lcuser "Lc-User-Pw-12345" lc@example.com >/dev/null 2>&1
docker exec "$C" "$HB/v-add-web-domain" lcuser lc.example.com >/dev/null 2>&1
docker exec "$C" sh -c 'echo lifecycle-ok > /home/lcuser/web/lc.example.com/public_html/index.html' 2>/dev/null
docker exec "$C" "$HB/v-add-cron-job" lcuser '*/5' '*' '*' '*' '*' 'true lc-cron-marker' >/dev/null 2>&1
user_cron() { docker exec "$C" crontab -l -u lcuser 2>/dev/null | grep -c 'lc-cron-marker'; }
[ "$(user_cron)" = 1 ] && ok "user cron job installed" || fail "user cron job was not installed"
[ "$(site)" = "lifecycle-ok" ] && ok "a new site is served" || fail "new site is not served (got: $(site | head -c 80))"
T0=$(date +%s); docker stop -t 90 "$C" >/dev/null; T1=$(date +%s)
echo "  stop took $((T1-T0))s, exit code $(docker inspect -f '{{.State.ExitCode}}' "$C")"
LOGS="$(docker logs "$C" 2>&1)"
[ "$(docker inspect -f '{{.State.ExitCode}}' "$C")" = "0" ] && ok "container exited 0 (not killed)" || fail "container did not exit cleanly"
echo "$LOGS" | grep -q 'mariadb stopped cleanly' && ok "MariaDB shut down cleanly" || fail "no clean MariaDB shutdown"
echo "$LOGS" | grep -q 'postgresql [0-9]* stopped cleanly' && ok "PostgreSQL shut down cleanly" || fail "no clean PostgreSQL shutdown"
if docker run --rm -v "$V-pg:/p" --entrypoint sh "$IMAGE" -c 'ls /p/*/main/postmaster.pid >/dev/null 2>&1'; then
  fail "stale postmaster.pid left behind"; else ok "no postmaster.pid left behind"; fi
SINCE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
docker start "$C" >/dev/null
wait_up "$SINCE" || fail "panel did not come back after stop/start"
if docker exec "$C" sh -c 'cat /var/log/postgresql/*.log 2>/dev/null' | grep -q 'not properly shut down'; then
  fail "PostgreSQL ran crash recovery"; else ok "PostgreSQL started without crash recovery"; fi
if docker exec "$C" sh -c 'cat /var/log/mysql/*.log /var/lib/mysql/*.err 2>/dev/null' | grep -qi 'crash recovery'; then
  fail "MariaDB ran crash recovery"; else ok "MariaDB started without crash recovery"; fi

[ "$(site)" = "lifecycle-ok" ] && ok "site served after stop/start" || fail "site not served after stop/start"

# ---------------------------------------------------------------------------
step "5. recreate on the same data"
docker stop -t 90 "$C" >/dev/null; docker rm "$C" >/dev/null
# shellcheck disable=SC2046
docker run -d --name "$C" $(vols "$V") $EXTRA "$IMAGE" >/dev/null
early_bad=0
for i in $(seq 1 30); do pw_ok "$PLACEHOLDER" && early_bad=1; sleep 2; done
[ "$early_bad" = 0 ] && ok "placeholder password rejected throughout restart" || fail "placeholder password was accepted during restart"
wait_up || fail "panel did not come up after recreate"
pw_ok "$PW" && ok "admin password survived the recreate" || fail "admin password lost on recreate"
[ "$(docker exec "$C" mariadb -N -e 'SELECT i FROM lc.t' 2>/dev/null)" = "42" ] && ok "MariaDB data survived" || fail "MariaDB data lost"
[ "$(docker exec "$C" su -s /bin/sh postgres -c "psql -tAc 'SELECT i FROM lc'" 2>/dev/null)" = "42" ] && ok "PostgreSQL data survived" || fail "PostgreSQL data lost"
[ "$(site)" = "lifecycle-ok" ] && ok "site served after recreate" || fail "site not served after recreate"
[ "$(user_cron)" = 1 ] && ok "user cron job survived the recreate" || fail "user cron job lost on recreate"
sleep 30
D="$(domains)"
[ "$D" = "lc.example.com" ] && ok "still no hostname domain after recreate" || fail "unexpected web domain(s): $D"
docker stop -t 90 "$C" >/dev/null; docker rm "$C" >/dev/null

# ---------------------------------------------------------------------------
step "5b. no password given: a random one is generated"
# shellcheck disable=SC2086
docker run -d --name "$C" -e PHP_APCU_SHM_SIZE=64M $EXTRA "$IMAGE" >/dev/null
if wait_up; then
  L="$(docker logs "$C" 2>&1)"
  GEN="$(echo "$L" | sed -n 's/.*generated admin password: //p' | head -1)"
  [ -n "$GEN" ] && ok "a generated password is printed in the log" || fail "no generated password in the log"
  [ -n "$GEN" ] && pw_ok "$GEN" && ok "the generated password works" || fail "the generated password does not work"
  pw_ok "$PLACEHOLDER" && fail "placeholder password accepted" || ok "placeholder password rejected"
  # PHP_APCU_SHM_SIZE: the size PHP-FPM itself reports, not just the file
  A="$(docker exec "$C" sh -c 'for b in /usr/sbin/php-fpm*; do "$b" -i 2>/dev/null | sed -n "s/^apc.shm_size => \([^ ]*\) .*/\1/p"; done' | sort -u | tr '\n' ' ')"
  [ "$A" = "64M " ] && ok "PHP_APCU_SHM_SIZE applied to every PHP-FPM (64M)" || fail "apc.shm_size is '$A', expected 64M"
else
  fail "panel did not come up without a password"
fi
docker rm -f "$C" >/dev/null

# ---------------------------------------------------------------------------
if [ -n "$OLD_IMAGE" ]; then
  step "6. upgrade from $OLD_IMAGE"
  # shellcheck disable=SC2046
  docker run -d --name "$C" -e APP_PASSWORD="$PW" $(vols "$V-up") "$OLD_IMAGE" >/dev/null
  if wait_up; then
    OLDVER="$(conf_ver)"; echo "  old image: HestiaCP $OLDVER"
    docker exec "$C" "$HB/v-add-user" lcuser "Lc-User-Pw-12345" lc@example.com >/dev/null 2>&1
    docker exec "$C" "$HB/v-add-web-domain" lcuser lc.example.com >/dev/null 2>&1
    docker exec "$C" sh -c 'echo lifecycle-ok > /home/lcuser/web/lc.example.com/public_html/index.html'
    domains | grep -qx lc.example.com && ok "site created on the old image" || fail "could not create a site on the old image"
    docker exec "$C" mariadb -e "CREATE DATABASE lc; CREATE TABLE lc.t (i INT); INSERT INTO lc.t VALUES (7);"
    docker exec "$C" su -s /bin/sh postgres -c "psql -qc 'CREATE TABLE lc (i int); INSERT INTO lc VALUES (7);'"
    echo "  old image: $(docker exec "$C" mariadb -N -e 'SELECT VERSION()' 2>/dev/null), PostgreSQL $(docker exec "$C" ls /etc/postgresql | tr '\n' ' ')"
    docker stop -t 30 "$C" >/dev/null; docker rm "$C" >/dev/null
    # shellcheck disable=SC2046
    docker run -d --name "$C" $(vols "$V-up") $EXTRA "$IMAGE" >/dev/null
    if wait_up; then
      NEWVER="$(pkg_ver)"; echo "  new image: HestiaCP $NEWVER (data now: $(conf_ver))"
      docker logs "$C" 2>&1 | grep -E '\[entrypoint\] (upgrading|HestiaCP|upgrade|WARN|[A-Z_]+_SYSTEM)' | sed 's/^/    /'
      if [ "$OLDVER" = "$NEWVER" ]; then
        echo "  NOTE: old and new image carry the same HestiaCP version; nothing to migrate"
      else
        # (captured first: `grep -q` closing the pipe early fails it under pipefail)
        UPLOG="$(docker logs "$C" 2>&1)"
        echo "$UPLOG" | grep -q "HestiaCP data upgraded to $NEWVER" && ok "upgrade routine ran ($OLDVER -> $NEWVER)" || fail "upgrade routine did not complete"
      fi
      [ "$(conf_ver)" = "$NEWVER" ] && ok "data version is now $NEWVER" || fail "data version is $(conf_ver), expected $NEWVER"
      docker exec "$C" sh -c 'ls /backup/hestia-upgrade/*/hst-upgrade-*.log >/dev/null 2>&1' && ok "upgrade log + backup kept under /backup/hestia-upgrade" || { [ "$OLDVER" = "$NEWVER" ] || fail "no upgrade log found"; }
      pw_ok "$PW" && ok "admin password survived the upgrade" || fail "admin password lost in the upgrade"
      echo "  new image: $(docker exec "$C" mariadb -N -e 'SELECT VERSION()' 2>/dev/null), PostgreSQL $(docker exec "$C" ls /etc/postgresql | tr '\n' ' ')"
      [ "$(docker exec "$C" mariadb -N -e 'SELECT i FROM lc.t' 2>/dev/null)" = "7" ] && ok "MariaDB data readable after the upgrade" || fail "MariaDB data not readable after the upgrade"
      docker exec "$C" mariadb-upgrade 2>&1 | grep -q 'no need to run' && ok "MariaDB system tables are current" || fail "MariaDB system tables were not upgraded"
      [ "$(docker exec "$C" su -s /bin/sh postgres -c "psql -tAc 'SELECT i FROM lc'" 2>/dev/null)" = "7" ] && ok "PostgreSQL data readable after the upgrade" || fail "PostgreSQL data not readable after the upgrade"
      pw_ok "$PLACEHOLDER" && fail "placeholder password accepted after upgrade" || ok "placeholder password rejected after upgrade"
      domains | grep -qx lc.example.com && ok "site still registered" || fail "site missing after upgrade"
      BODY="$(site)"
      [ "$BODY" = "lifecycle-ok" ] && ok "hosted site still serves its content" || fail "hosted site broken after upgrade (got: $(echo "$BODY" | head -c 120))"
      docker exec "$C" curl -k -s https://localhost:8083/login/ | grep -q 'name="user"' && ok "panel login renders after upgrade" || fail "panel login broken after upgrade"
      echo "--- upgrade log (tail) ---"
      docker exec "$C" sh -c 'tail -n 40 /backup/hestia-upgrade/*/hst-upgrade-*.log 2>/dev/null' | sed 's/^/    /'
    else
      fail "new image did not come up on the old data"
    fi
  else
    fail "old image did not come up"
  fi
fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
