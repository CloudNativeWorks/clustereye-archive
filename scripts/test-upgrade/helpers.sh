#!/usr/bin/env bash
# helpers.sh — shared by tests/*.sh. Source it first; end a test file with "finish".
#
#   check <name> <rc>              PASS/FAIL line; a failure also shows the last run's output
#   run <cmd...>                   sets OUT (stdout + stderr) and RC
#   lib <function> [args]          calls a function of deploy/standalone/lib
#   install_old <api> <ui>         a running server in the layout before the path moves
#   start_site                     local archive.clustereye.com (scripts; see publish)
#   publish <api> <ui>             mirrors one version of each component on the site
#   make_package <new dir> <api> <ui> [notes]   unpacked, signed package, made by tools/ce_update.py;
#                                  the .ceupdate and latest.json go to the site
#   hide_cmd / unhide_cmd <name>   takes a command away and puts it back
#   fake <name> < <script>         a command found before the real one; fake_log prints its calls
#   no_fakes                       removes them
#   on_tty <cmd...>                like run, with a real terminal as stdin, stdout and stderr
#   api_behaviour <mode> [version] see fakes/clustereye-api.py
#   start_database                 PostgreSQL for install_old; call it once, before
#   state                          every installed file, to compare before and after
#   phase / phase_message / exit_code   of status.json
#   cut_off <command> <pattern> <cmd...>   runs <cmd>, and kills all of it with
#                                  SIGKILL just before <command> is called with
#                                  arguments that match <pattern>
#   hold_port / free_port          another process on 127.0.0.1:7777, and a site
#                                  for nginx on that port: "nginx -t" accepts it,
#                                  a reload does not
set -uo pipefail
# install_old wipes the server's directories: never outside the container.
[[ -f /.dockerenv && -d /repo/scripts/test-upgrade ]] \
  || { echo "helpers.sh only runs in the test container" >&2; exit 2; }

REPO=/repo
T=/run/ce-test          # control files and logs of the fakes
SRC="$T/standalone"     # deploy/standalone with the throwaway release key
SITE="$T/site"
FAIL=0 OUT="" RC=0

mkdir -p "$T"; chmod 0755 "$T"

check() {
  if [[ "$2" == 0 ]]; then echo "PASS: $1"; return; fi
  echo "FAIL: $1"; FAIL=1
  [[ -n "$OUT" ]] && printf '%s\n' "$OUT" | sed 's/^/      | /'
  return 0
}
finish() { exit "$FAIL"; }
run() { OUT="$("$@" 2>&1)"; RC=$?; }
on_tty() {
  declare -f lib > "$T/on-tty.sh"
  printf 'SRC=%q\n%s\n' "$SRC" "$(printf '%q ' "$@")" >> "$T/on-tty.sh"
  OUT="$(script -qec "bash $T/on-tty.sh" /dev/null </dev/null 2>&1)"; RC=$?
}

FAKES=/run/ce-test/fakes
mkdir -p "$FAKES"; export PATH="$FAKES:$PATH"
no_fakes() { rm -f /run/ce-test/fakes/*; hash -r; }
no_fakes
fake() {
  { printf '#!/bin/bash\necho "%s $*" >> %s/fake.log\n' "$1" "$T"; cat; } > "$FAKES/$1"; chmod 0755 "$FAKES/$1"; hash -r
}
fake_log() { cat "$T/fake.log" 2>/dev/null; : > "$T/fake.log"; }

# ── Throwaway release key ───────────────────────────────────
test_gpg() { gpg --homedir "$T/gnupg" --batch --quiet --pinentry-mode loopback --passphrase '' "$@"; }
new_key() { # <mail> → fingerprint
  test_gpg --quick-gen-key "$1" ed25519 sign never 2>/dev/null
  test_gpg --with-colons --list-keys "$1" | awk -F: '$1 == "fpr" { print $10; exit }'
}
if [[ ! -d "$T/gnupg" ]]; then
  mkdir -m 0700 "$T/gnupg"
  new_key release@example.invalid > "$T/fpr"
  new_key other@example.invalid > "$T/other-fpr"
fi
TEST_FPR=$(cat "$T/fpr")
OTHER_FPR=$(cat "$T/other-fpr")
export CE_TESTING=1 CE_RELEASE_FPR="$TEST_FPR"
export CE_VERIFY_LIMIT=15 CE_VERIFY_SCHEMA_LIMIT=40 CE_VERIFY_SETTLE=0 CE_VERIFY_PROBE=6 CE_VERIFY_NGINX=5

rm -rf /run/ce-test/standalone
cp -R "$REPO/deploy/standalone" "$SRC"
test_gpg --armor --export "$TEST_FPR" > "$SRC/lib/release-key.asc"

# ── Calling the libraries ───────────────────────────────────
lib() {
  bash -c '
    set -Euo pipefail
    export CE_SCRIPT_DIR=$1; shift
    for l in common secrets dirs download config tls nginx verify progress rollback package backup helper postgresql influxdb clickhouse systemd; do
      source "$CE_SCRIPT_DIR/lib/$l.sh" || exit 99
    done
    "$@"' lib "$SRC" "$@"
}

# ── Artifacts ───────────────────────────────────────────────
fake_api() { # <version>; without the upgrade helper when $T/no-helper.<version> exists
  local drop='^$'; [[ ! -e "$T/no-helper.$1" ]] || drop=clustereye-upgrade-helper
  sed "s/@VERSION@/$1/g; /$drop/d" "$REPO/scripts/test-upgrade/fakes/clustereye-api.py"
}
fake_ui() { # <version> <dest.tar.gz>; laid out like the real one
  local d; d=$(mktemp -d)
  mkdir "$d/assets"
  echo "<html>ui $1</html>" > "$d/index.html"
  echo "{\"version\":\"$1\"}" > "$d/version.json"
  echo "window.CLUSTEREYE_CONFIG = { VERSION: '1.0.0' };" > "$d/config.js"
  echo "// $1" > "$d/assets/app-$1.js"
  chmod -R u=rwX,go=rX "$d"
  tar -C "$d" -czf "$2" .
}
mirror() { # <downloads dir> <api> <ui>
  local a="$1/api/v$2" u="$1/ui/v$3"
  mkdir -p "$a" "$u"
  fake_api "$2" > "$a/clustereye-api"
  (cd "$a" && sha256sum clustereye-api > clustereye-api.sha256 \
    && gzip -nf clustereye-api && sha256sum clustereye-api.gz > clustereye-api.gz.sha256)
  fake_ui "$3" "$u/clustereye.tar.gz"
  (cd "$u" && sha256sum clustereye.tar.gz > clustereye.tar.gz.sha256)
}

# ── Packages ────────────────────────────────────────────────
sign_manifest() { # <dir> [fingerprint] [extra gpg args]
  local d="$1" fpr="${2:-$TEST_FPR}"
  test_gpg --yes "${@:3}" --local-user "$fpr" --armor --detach-sign \
    --output "$d/manifest.json.asc" "$d/manifest.json"
}
# After a deliberate change to SHA256SUMS: make the manifest match and sign it.
reseal() { # <dir>
  local sum; sum=$(sha256sum "$1/SHA256SUMS" | cut -d' ' -f1)
  sed -i "s/\"files_sha256\": \"[0-9a-f]*\"/\"files_sha256\": \"$sum\"/" "$1/manifest.json"
  sign_manifest "$1"
}
make_package() { # <new dir> <api> <ui> [notes]
  local w; w=$(mktemp -d)
  mkdir -p "$w/deploy" "$w/updates"
  cp -R "$SRC" "$w/deploy/standalone"
  mirror "$w/downloads" "$2" "$3"
  ( set -e
    cd "$w"
    tool=$REPO/tools/ce_update.py
    python3 "$tool" add-release --api "$2" --ui "$3" --rollback-floor "${ROLLBACK_FLOOR:-1.0.0}" \
      --notes "${4:-First note | Second note}" --date 2026-12-01
    python3 "$tool" build --out updates
    sign_manifest updates/.stage
    python3 "$tool" pack --out updates
    mkdir -p "$1"
    tar -xf "updates/clustereye-api$2-ui$3.ceupdate" -C "$1"
    mkdir -p "$SITE/updates"
    cp "updates/clustereye-api$2-ui$3.ceupdate" updates/latest.json "$SITE/updates/"
  )
  # Not "( … ) || …": that would switch set -e off inside.
  local rc=$?
  [[ $rc == 0 ]] || { echo "make_package $2 $3 failed" >&2; exit 99; }
}

# ── Local archive site ──────────────────────────────────────
start_site() {
  mkdir -p "$SITE/deploy"
  rm -rf /run/ce-test/site/deploy/standalone
  cp -R "$SRC" "$SITE/deploy/standalone"
  /usr/bin/curl -fs -o /dev/null http://127.0.0.1:9000/ && return 0
  (cd "$SITE" && exec setsid python3 "$REPO/scripts/test-upgrade/fakes/site.py" >/dev/null 2>&1) &
  wait_http http://127.0.0.1:9000/
}
publish() { # <api> <ui>
  mirror "$SITE/downloads" "$1" "$2"
  echo "$1" > "$SITE/downloads/api/LATEST"
  echo "$2" > "$SITE/downloads/ui/LATEST"
}
wait_http() {
  local _
  for _ in $(seq 1 100); do /usr/bin/curl -fsk -o /dev/null "$1" && return 0; sleep 0.1; done
  return 1
}

# ── Server state ────────────────────────────────────────────
api_behaviour() { echo "$1" > "$T/api-behaviour${2:+.$2}"; }
hide_cmd()   { mv "/usr/bin/$1" "/usr/bin/.hidden-$1"; hash -r; }
unhide_cmd() { mv "/usr/bin/.hidden-$1" "/usr/bin/$1"; hash -r; }
served_api() { /usr/bin/curl -fs http://127.0.0.1:8080/version; }
served_ui()  { /usr/bin/curl -fsk https://127.0.0.1/version.json; }
phase()         { sed -n 's/^{"format":1,"phase":"\([a-z_]*\)".*/\1/p' /var/lib/clustereye-upgrade/status.json; }
exit_code()     { sed -n 's/^.*,"exit_code":\([0-9a-z]*\),.*/\1/p' /var/lib/clustereye-upgrade/status.json; }
phase_message() { sed -n 's/^.*"message":"\([^"]*\)".*/\1/p' /var/lib/clustereye-upgrade/status.json; }
marker()        { tr '\n' ' ' < /var/lib/clustereye-upgrade/installed-versions; }
# Content, owner, mode and link target of everything an upgrade may touch. Not
# the new TLS folder, the nginx backups and the public progress, which a restore
# leaves, nor what is only staged (*.new).
state() {
  local f
  find /usr/local/bin /usr/share/clustereye /etc/clustereye /etc/nginx/clustereye /etc/nginx/conf.d \
      -path /usr/share/clustereye/upgrade-status -prune -o -path /etc/nginx/clustereye/tls -prune -o -path /etc/nginx/clustereye -prune -o -name 'clustereye.conf.*' -prune -o -name '*.new' -prune -o -print 2>/dev/null | sort |
    while IFS= read -r f; do
      stat -c '%n %U:%G %a %N' "$f"
      [[ ! -f "$f" ]] || sha256sum < "$f"
    done
  find /etc/nginx/clustereye -name '*.inc' -exec sha256sum {} + 2>/dev/null | sort
  return 0  # the folder need not exist
}

# As if <hours> had passed since the backup <name> was made: gives it an older
# date, in its record too, and prints the new name. "same" keeps the server's
# boot, with CE_UPTIME as its uptime now; otherwise it was restarted since.
age_backup() { # <name> <hours> [same]
  local dir=/var/lib/clustereye-upgrade new
  new="clustereye-$(date -u -d "$2 hours ago" +%Y%m%dT%H%M%SZ)-${1#clustereye-*Z-}"
  mv "$dir/backups/$1" "$dir/backups/$new"
  if [[ -f $dir/first-backup ]]; then
    sed -i "s/=$1\$/=$new/" $dir/first-backup
    [[ "${3:-}" == same ]] || sed -i 's/^boot=.*/boot=another/' $dir/first-backup
  fi
  echo "$new"
}

cut_off() { # RC is 137 when it was killed
  local cmd="$1" pattern="$2" real; shift 2
  real=$(command -v "$cmd"); rm -rf /run/ce-test/cut; mkdir "$T/cut"
  printf '#!/bin/bash\ncase "$*" in %s) kill -KILL -- "-$(cat %s/victim)"; sleep 5 ;; esac\nexec %s "$@"\n' "$pattern" "$T" "$real" > "$T/cut/$cmd"
  chmod 0755 "$T/cut/$cmd"
  OUT="$(PATH="$T/cut:$PATH" setsid -w bash -c 'echo $$ > "$1"; shift; exec "$@"' x "$T/victim" "$@" 2>&1)"; RC=$?
}
hold_port() {
  python3 -c 'import socket, time; s = socket.create_server(("127.0.0.1", 7777)); time.sleep(3600)' & HOLDER=$!
  until (: > /dev/tcp/127.0.0.1/7777) 2>/dev/null; do sleep 0.1; done
}
other_site() { echo 'server { listen 127.0.0.1:7777; }' > /etc/nginx/conf.d/zzz.conf; }
free_port() { rm -f /etc/nginx/conf.d/zzz.conf; kill "$HOLDER"; wait "$HOLDER" 2>/dev/null; }

# One small cluster on port 5433, which install_old then puts into secrets.env.
start_database() {
  local data=/run/ce-test/db
  for DB_BIN in /usr/lib/postgresql/*/bin /usr/bin; do [[ -x "$DB_BIN/initdb" ]] && break; done
  rm -rf /run/ce-test/db; install -d -o postgres -g postgres "$data"
  (cd / && runuser -u postgres -- "$DB_BIN/initdb" -D "$data" -A trust >/dev/null \
    && printf "port = 5433\nlisten_addresses = '127.0.0.1'\nunix_socket_directories = '/tmp'\nfsync = off\nlogging_collector = off\n" >> "$data/postgresql.conf" \
    && runuser -u postgres -- "$DB_BIN/pg_ctl" -D "$data" -w -l "$data/log" start >/dev/null \
    && runuser -u postgres -- psql -qh /tmp -p 5433 -c "CREATE ROLE clustereye LOGIN SUPERUSER" -c "CREATE DATABASE clustereye OWNER clustereye" \
    && runuser -u postgres -- psql -qh /tmp -p 5433 -d clustereye -c "CREATE TABLE users AS SELECT 1 AS id") \
    || { cat "$data/log" >&2; exit 99; }
  WITH_DATABASE=1
  trap '(cd / && runuser -u postgres -- "$DB_BIN/pg_ctl" -D /run/ce-test/db -m immediate stop >/dev/null)' EXIT
}

# A server as earlier installers left it: includes and versions marker in
# /etc/clustereye, which belongs to clustereye. API and nginx are running.
install_old() { # <api> <ui>
  local f
  systemctl stop clustereye-api; systemctl stop nginx
  rm -rf /etc/clustereye /var/lib/clustereye /var/lib/clustereye-upgrade \
         /etc/nginx/clustereye /etc/nginx/conf.d/clustereye.conf* /usr/share/clustereye \
         /usr/local/bin/clustereye-api /usr/local/bin/clustereye-api.* /etc/systemd/system/clustereye-upgrade*
  rm -f /run/ce-test/shutdown /run/ce-test/jobs /run/ce-test/api-behaviour* /run/ce-test/nginx-test-fails /run/ce-test/slow-schema-seconds /run/ce-test/slow-start-seconds /run/ce-test/stop-fails /run/ce-test/restart-delay /run/ce-test/*.log
  getent passwd clustereye >/dev/null \
    || useradd --system --user-group --home-dir /var/lib/clustereye --no-create-home \
         --shell /usr/sbin/nologin clustereye

  install -d -m 0755 /usr/share/clustereye/web /etc/systemd/system
  install -d -m 0750 -o clustereye -g clustereye /etc/clustereye /var/lib/clustereye
  install -d -m 0755 /etc/clustereye/tls
  cp "$SRC/templates/clustereye-api.service" /etc/systemd/system/

  cat > /etc/clustereye/secrets.env <<'ENV'
# ClusterEye API Secrets
JWT_SECRET_KEY=0123456789abcdef0123456789abcdef
ENCRYPTION_KEY=abcdef0123456789abcdef0123456789
DB_HOST=localhost
DB_PASSWORD=p$a#s "x"
ENV
  [[ -z "${WITH_DATABASE:-}" ]] \
    || printf 'DB_HOST=127.0.0.1\nDB_PORT=5433\nDB_USER=clustereye\nDB_NAME=clustereye\nDB_SSLMODE=disable\n' >> /etc/clustereye/secrets.env
  chown clustereye:clustereye /etc/clustereye/secrets.env
  chmod 0600 /etc/clustereye/secrets.env

  if [[ ! -f "$T/tls.key" ]]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
      -subj /CN=test -keyout "$T/tls.key" -out "$T/tls.crt" 2>/dev/null
  fi
  install -m 0600 "$T/tls.key" /etc/clustereye/tls/server.key
  install -m 0644 "$T/tls.crt" /etc/clustereye/tls/server.crt

  # Today's nginx templates, with the old include paths and without the id.
  local old='s#/etc/nginx/clustereye/#/etc/clustereye/#g'
  sed "$old" "$SRC/templates/nginx-locations.inc" > /etc/clustereye/nginx-locations.inc
  sed "$old" "$SRC/templates/nginx-security-headers.inc" \
    | CE_HSTS_HEADER='# none' envsubst '$CE_HSTS_HEADER' > /etc/clustereye/nginx-security-headers.inc
  { sed -e "$old" -e '/nginx-config-id/d' -e 's/\${CE_SERVER_NAME}/_/' "$SRC/templates/nginx.conf" \
      | CE_PORT=443 CE_LISTEN_V6_SSL='' CE_NGINX_TLS_CERT=/etc/clustereye/tls/server.crt CE_NGINX_TLS_KEY=/etc/clustereye/tls/server.key \
        envsubst '$CE_PORT $CE_LISTEN_V6_SSL $CE_NGINX_TLS_CERT $CE_NGINX_TLS_KEY $CE_NGINX_TLS_MORE'
    sed -e "$old" -e 's/\${CE_SERVER_NAME}/_/' "$SRC/templates/nginx-http-block.conf" | CE_HTTP_PORT=80 CE_LISTEN_V6_HTTP='' envsubst '$CE_HTTP_PORT $CE_LISTEN_V6_HTTP'
  } > /etc/nginx/conf.d/clustereye.conf

  fake_api "$1" > /usr/local/bin/clustereye-api; chmod 0755 /usr/local/bin/clustereye-api
  f=$(mktemp); fake_ui "$2" "$f"; tar -xzf "$f" -C /usr/share/clustereye/web
  CE_DISPLAY_HOST=ce.example.com CE_PORT_SUFFIX='' CE_UI_VERSION="$2" \
    envsubst '$CE_DISPLAY_HOST $CE_PORT_SUFFIX $CE_UI_VERSION' \
    < "$SRC/templates/config.js.tmpl" > /usr/share/clustereye/web/config.js
  printf 'api=%s\nui=%s\n' "$1" "$2" > /etc/clustereye/installed-versions

  systemctl start clustereye-api; systemctl start nginx
  if ! wait_http http://127.0.0.1:8080/health || ! wait_http https://127.0.0.1/version.json; then
    echo "install_old: the old server did not start" >&2
    cat "$T/api.log" >&2; nginx -t >&2
    exit 99
  fi
  : > "$T/systemctl.log"
}
