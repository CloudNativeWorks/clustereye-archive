#!/usr/bin/env bash
# backup::check and backup::run, against a real PostgreSQL on port 5433.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
B=/var/lib/clustereye-upgrade/backups
ENVF=/etc/clustereye/secrets.env
PW='p$a#s "x"'
EXCLUDED="query_v2_shadow_evaluations baseline_shadow_evaluations baseline_shadow_cycle_counters query_v2_shadow_cycle_counters postgres_missing_index_snapshots"

# ── The database ────────────────────────────────────────────
PGBIN=$(compgen -G '/usr/lib/postgresql/*/bin' | tail -n 1); PGBIN="${PGBIN:-/usr/bin}"
PGD=/var/lib/postgresql/ce-test
MAJOR=$("$PGBIN/postgres" --version | grep -oE '[0-9]+' | head -n 1)
pg() { (cd / && runuser -u postgres -- "$@"); }
sql() { pg "$PGBIN/psql" -h /tmp -p 5433 -XAtq -v ON_ERROR_STOP=1 -d "${2:-clustereye}" -c "$1"; }
install -d -o postgres -g postgres /var/lib/postgresql
pg "$PGBIN/initdb" -D "$PGD" -A trust >/dev/null || exit 99
install -m 0600 -o postgres "$T/tls.key" "$PGD/server.key"; install -m 0644 "$T/tls.crt" "$PGD/server.crt"
cat >> "$PGD/postgresql.conf" <<'CONF'
port = 5433
listen_addresses = '127.0.0.1'
unix_socket_directories = '/tmp'
password_encryption = 'scram-sha-256'
ssl = on
fsync = off
logging_collector = off
CONF
hba() { # <host|hostssl>
  printf 'local all all trust\n%s all all 127.0.0.1/32 scram-sha-256\n' "$1" > "$PGD/pg_hba.conf"
  pg "$PGBIN/pg_ctl" -D "$PGD" reload >/dev/null 2>&1; sleep 0.3
}
hba host
pg "$PGBIN/pg_ctl" -D "$PGD" -w -l "$PGD/log" start >/dev/null || { cat "$PGD/log"; exit 99; }
trap 'pg "$PGBIN/pg_ctl" -D "$PGD" -m immediate stop >/dev/null' EXIT
sql "CREATE ROLE clustereye LOGIN SUPERUSER PASSWORD '$PW'" postgres
sql "CREATE DATABASE clustereye OWNER clustereye" postgres
sql "CREATE TABLE users (id serial PRIMARY KEY, name text); INSERT INTO users(name) SELECT 'u' || g FROM generate_series(1,500) g;
     CREATE TABLE brand_new_table (id int REFERENCES users(id)); INSERT INTO brand_new_table SELECT generate_series(1,40)"
for t in $EXCLUDED; do
  sql "CREATE TABLE $t (id bigserial PRIMARY KEY, payload text); INSERT INTO $t(payload) SELECT repeat(md5(g::text), 30) FROM generate_series(1,2000) g"
done
settings() { # [KEY=value ...] on top of the working ones; "KEY=" empties one
  { printf 'JWT_SECRET_KEY=0123456789abcdef0123456789abcdef\n'
    printf 'DB_HOST=127.0.0.1\nDB_PORT=5433\nDB_USER=clustereye\nDB_PASSWORD=%s\nDB_NAME=clustereye\nDB_SSLMODE=disable\n' "$PW"
    [[ $# == 0 ]] || printf '%s\n' "$@"; } > "$ENVF"
}
settings
dumps() { ls -A "$B" 2>/dev/null; }
succeeded() { lib rollback::end_series; }   # as at the end of an upgrade that works
clear_dumps() { rm -f /var/lib/clustereye-upgrade/backups/*; succeeded; }
backup_run() { lib eval 'backup::run || exit $?'; }
no_partial() { [[ -z "$(dumps)" ]]; }
check_fails() { # <name> <text the reason must contain ...>: backup::check says why, in one line on stdout
  local name="$1" t bad=0; shift
  # As a caller does it: reason=$(backup::check) || ...
  OUT="$(lib eval 'reason=$(backup::check) || { echo "$reason"; exit 1; }' 2>"$T/err")"; RC=$?
  [[ $RC == 1 && -n "$OUT" && "$(wc -l <<< "$OUT")" == 1 && ! -s "$T/err" ]] || bad=1
  for t in "$@"; do [[ "$OUT" == *"$t"* ]] || bad=1; done
  OUT+=$'\n'"stderr: $(cat "$T/err") rc=$RC"; check "$name" $bad
}

# ── The exclusion list ──────────────────────────────────────
run grep -vE '^(#|$)' "$REPO/deploy/standalone/lib/backup-exclude.txt"
[[ "$(sort <<< "$OUT")" == "$(tr ' ' '\n' <<< "$EXCLUDED" | sort)" ]]; check "exactly the five agreed tables are excluded" $?

# ── A good backup ───────────────────────────────────────────
run lib backup::check; [[ $RC == 0 && -z "$OUT" ]]; check "check: ready, nothing printed" $?
run lib eval 'CE_FROM_API_VERSION=1.6.81; backup::run && echo "path=$CE_BACKUP_PATH"'
F=$(sed -n 's/^path=//p' <<< "$OUT")
[[ $RC == 0 && "$F" =~ ^$B/clustereye-[0-9]{8}T[0-9]{6}Z-api1\.6\.81\.dump$ && -s "$F" ]]; check "run: backup written, CE_BACKUP_PATH set" $?
[[ "$(stat -c '%U:%G %a' "$F" "$B")" == $'root:root 600\nroot:root 700' ]]; check "readable by root only" $?
[[ "$OUT" != *"$PW"* && "$OUT" != *written* ]]; check "password not printed, no progress lines without a terminal" $?
[[ "$(dumps)" == "${F##*/}" ]]; check "nothing else left in the directory" $?
# The documented restore, taken from the comment in backup.sh.
sed -n '/^# Restore/,/^$/s/^#   //p' "$SRC/lib/backup.sh" > "$T/restore.sh"
[[ "$(grep -c -- --exit-on-error "$T/restore.sh") $(grep -c transaction_timeout "$T/restore.sh")" == "1 1" ]]; check "backup.sh documents the restore, also for a newer client" $?
documented() { # <backup> <bin> <pattern of the commands to run> [sed script]
  run bash -ec "F='$1'; BIN='$2'; export PGHOST=/tmp PGPORT=5433; cd /; $(grep -E "$3" "$T/restore.sh" | sed "${4:-}")"
}
documented "$F" "$PGBIN" 'createdb|--exit-on-error'
[[ $RC == 0 && -z "$OUT" ]]; check "the documented commands restore into an empty database" $?
[[ "$(sql 'SELECT count(*) FROM users' clustereye_restore) $(sql 'SELECT count(*) FROM brand_new_table' clustereye_restore)" == "500 40" ]]; check "an unlisted table keeps its rows" $?
n=""; for t in $EXCLUDED; do n+="$(sql "SELECT count(*) FROM $t" clustereye_restore) "; done
OUT="$n"; [[ "$n" == "0 0 0 0 0 " ]]; check "excluded tables exist and are empty" $?
[[ "$(sql "SELECT nextval('query_v2_shadow_evaluations_id_seq')" clustereye_restore)" == 2001 ]]; check "their id sequences go on" $?

documented "$F" "$PGBIN" RENAME
[[ $RC == 0 && "$(sql 'SELECT count(*) FROM users') $(sql 'SELECT count(*) FROM query_v2_shadow_evaluations' clustereye_damaged)" == "500 2000" ]]; check "the documented renames put it in place" $?
sql 'ALTER DATABASE clustereye RENAME TO restored' postgres; sql 'ALTER DATABASE clustereye_damaged RENAME TO clustereye' postgres
# On another server, which insists on TLS: the export line of the comment, and
# nobody for postgres. For both ways to restore.
hba hostssl
for how in --exit-on-error transaction_timeout; do
  HOME=/root PGPASSWORD="$PW" documented "$F" "$PGBIN" "^export|createdb|$how" 's/-u postgres --/-u nobody --/g; s/<server>/127.0.0.1/; s/5432/5433/; s/<administrator>/clustereye/'
  [[ $RC == 0 && -z "$OUT" && "$(sql 'SELECT count(*) FROM users' clustereye_restore)" == 500 ]]; check "the variant for another server ($how)" $?
  sql 'DROP DATABASE clustereye_restore' postgres
done
hba host

# ── Password, while pg_dump waits for a lock ────────────────
# The size query skips excluded tables; pg_dump locks them, so it waits here.
hold_lock() { sql "BEGIN; LOCK TABLE postgres_missing_index_snapshots; SELECT pg_sleep($1); COMMIT" >/dev/null 2>&1 & sleep 0.5; }
hold_lock 4
( while :; do
    for p in /proc/[0-9]*/cmdline; do tr '\0' ' ' < "$p"; echo; done 2>/dev/null
    sleep 0.1
  done > "$T/cmdlines" ) & sampler=$!
run backup_run; kill $sampler 2>/dev/null; wait
[[ $RC == 0 ]] && grep -q 'pg_dump.*--lock-wait-timeout=60s' "$T/cmdlines" && ! grep -v tr "$T/cmdlines" | grep -qF 'a#s'
check "password not on any command line during the dump" $?

# ── Retention ───────────────────────────────────────────────
REC=/var/lib/clustereye-upgrade/first-backup
made=()
make() { local i; for ((i = 0; i < $1; i++)); do made+=("$(lib eval 'backup::run >/dev/null && echo "${CE_BACKUP_PATH##*/}"')"); done; }
left() { # <which of made[] must be left ...>
  local i want=""; for i in "$@"; do want+="${made[i]}"$'\n'; done
  OUT="$(dumps)"$'\n'"record: $(cat "$REC" 2>&1)"$'\n'"made: ${made[*]}"
  [[ "$(dumps)"$'\n' == "$want" ]]
}
clear_dumps
make 2; left 0 1;       check "two attempts: both backups kept" $?
[[ "$(stat -c '%U %a' "$REC")" == "root 600" ]]; check "the record of the first one belongs to root" $?
make 3; left 0 3 4;     check "five failed attempts: the first backup and the newest two" $?
succeeded; left 0 3 4;  check "a success alone deletes nothing" $?
make 1; left 4 5;       check "the next attempt after a success: two again" $?
make 3; left 5 7 8;     check "and now its first backup is the one that stays" $?
sed -i 's/^api=.*/api=1.6.80/' "$REC"
make 2; left 9 10;      check "a record for another installed API, as after a success cut off here, does not count" $?
rm /var/lib/clustereye-upgrade/first-backup; made=($(dumps)); make 2; left 0 2 3; check "record lost: the oldest backup is taken for the first one" $?
echo garbage > "$REC"; made=($(dumps)); make 1; left 0 2 3; check "record unreadable: the same" $?
printf 'backup=../installed-versions\napi=1.6.81\nui=1.6.90\n' > "$REC"; touch /var/lib/clustereye-upgrade/installed-versions
made=($(dumps)); make 1; left 0 2 3; check "a record that is no name of a backup: the same" $?
mv "$B/${made[0]}" "$T/deleted"; made=($(dumps)); make 2; left 0 2 3; check "first backup removed by hand: the oldest one left takes its place" $?
rm /var/lib/clustereye-upgrade/first-backup; mkdir "$REC"; n=$(dumps | wc -l); run backup_run
[[ $RC == 0 && "$(dumps | wc -l)" == $((n + 1)) && "$OUT" == *WARN* ]]; check "record cannot be written: the backup counts, and none is deleted" $?
rmdir /var/lib/clustereye-upgrade/first-backup
clear_dumps; made=(); make 1
export CE_BACKUP_FREE_BYTES=500000000; check_fails "not enough space: says which backup must stay" "free" "${made[0]}"; unset CE_BACKUP_FREE_BYTES
# A series ends 24 hours after its last backup.
series() { clear_dumps; made=(); make "$1"; }
age() { made[$1]=$(age_backup "${made[$1]}" "${@:2}"); }
series 1; age 0 3600; make 3; left 1 2 3; check "January and June: the old backup goes, the first one of June stays" $?
make 2; left 1 4 5;                       check "also after two more attempts" $?
series 3; age 0 60; age 1 50; age 2 23; make 2; left 0 3 4; check "attempts less than 24 hours apart: one series, however long it takes" $?
series 2; age 0 49; age 1 25; make 1; left 1 2; make 2; left 2 3 4; check "25 hours without an attempt: a new series" $?
rm /var/lib/clustereye-upgrade/first-backup
made=($(dumps)); age 0 3600; make 3; left 1 4 5; check "record lost: the series is taken from the dates" $?
# The clock was changed. While the server runs, its uptime tells the truth.
export CE_UPTIME=1000000
series 3; age 2 720 same; CE_UPTIME=1003600; make 2; left 0 3 4
check "clock set forward, one hour of uptime: the same series" $?
CE_UPTIME=1000000; series 3; CE_UPTIME=1100000; make 2; left 3 4; check "clock set back, 27 hours of uptime: a new series" $?
unset CE_UPTIME
series 3; age 2 -720; make 2; OUT="$(dumps) / ${made[*]}"; [[ -e "$B/${made[0]}" && -e "$B/${made[4]}" && "$(dumps | wc -l)" == 3 ]]; check "last backup in the future after a restart: the same series" $?
series 2; age 1 -720; mv "$B/${made[0]}" "$B/$(sed 's/api.*/api1.0.0.dump/' <<< "${made[0]}")"; rm /var/lib/clustereye-upgrade/first-backup; OLD=$(dumps | head -n 1)
make 3; OUT="$(dumps)"; [[ -e "$B/$OLD" && "$(wc -l <<< "$OUT")" == 3 ]]; check "record lost and a date in the future: the oldest stays, three in all" $?
# A date in the future must not stop a later series from ending.
series 1; touch "$B/clustereye-20990101T000000Z-api9.9.9.dump"; age 0 3600; make 3; OUT="$(dumps) / ${made[*]}"; [[ -e "$B/${made[1]}" && ! -e "$B/${made[0]}" && "$(dumps | wc -l)" == 3 ]]; check "a stray file from 2099: January and June are still told apart" $?
clear_dumps
touch "$B/clustereye-20990101T000000Z-api9.9.9.dump" "$B/clustereye-20990102T000000Z-api9.9.9.dump" "$B/notes.txt"
run lib eval 'backup::run >/dev/null && [[ -s "$CE_BACKUP_PATH" ]]'
[[ $RC == 0 && "$(ls "$B"/*.dump | wc -l)" == 3 && -e "$B/notes.txt" ]]; check "the new backup survives a clock that went back; other files stay" $?
clear_dumps

# ── Reasons ─────────────────────────────────────────────────
export CE_BACKUP_FREE_BYTES=500000000
check_fails "not enough space: needed, free and filesystem named" "1.1GiB needed" "476MiB free" "$(df --output=target /var/lib | tail -n 1) "
# The size needed leaves the excluded tables out (about 10 MB here) and adds 1 GiB.
CE_BACKUP_FREE_BYTES=$((1073741824 + 4000000)); run lib backup::check; [[ $RC == 0 ]]; check "excluded tables do not count towards the space needed" $?
CE_BACKUP_FREE_BYTES=1073741824; run lib backup::check; [[ $RC == 1 ]]; check "1 GiB on top is required" $?
CE_BACKUP_FREE_BYTES=5; CE_TESTING=0 run lib backup::check; [[ $RC == 0 ]]; check "the free space override works in tests only" $?
unset CE_BACKUP_FREE_BYTES
# /dev/shm is a small filesystem of its own in the container.
mkdir /dev/shm/vol; mv "$B" "$B.away"; ln -s /dev/shm/vol "$B"
check_fails "the filesystem behind a link is the one named" "/dev/shm" "free"
rm /var/lib/clustereye-upgrade/backups; mv "$B.away" "$B"

# A client of the server's major version that tests can shape, newer than the
# real one; its psql and pg_restore are the real ones.
V=/usr/lib/postgresql/99/bin
remove_fake() { rm -rf /usr/lib/postgresql/99; }
fake_dump() { # <body> [version]
  mkdir -p "$V"; ln -sf "$PGBIN/psql" "$PGBIN/pg_restore" "$PGBIN/createdb" "$V/"
  printf '#!/bin/bash\nif [[ "$1" == --version ]]; then echo "pg_dump (PostgreSQL) %s"; exit; fi\n%s\n' "${2:-$MAJOR.99}" "$1" > "$V/pg_dump"
  chmod 0755 "$V/pg_dump"
}
fake_dump 'echo PGDMPhalf; echo "pg_dump: error: disk on fire" >&2; exit 1'
run backup_run; [[ $RC == 1 && "$OUT" == *"disk on fire"* && "$OUT" != *"Command failed"* ]] && no_partial; check "failing pg_dump: its message, no partial file, non-zero" $?
fake_dump 'echo not a dump'
run backup_run; [[ $RC == 1 ]] && no_partial; check "pg_dump that reports success but wrote no archive: refused" $?
fake_dump 'exit 0'
run backup_run; [[ $RC == 1 ]] && no_partial; check "empty dump refused" $?
fake_dump "exec $PGBIN/pg_dump \"\$@\""
succeeded; touch "$B/clustereye-20200101T000000Z-api1.0.0.dump" "$B/clustereye-20200102T000000Z-api1.0.0.dump" "$B/clustereye-20200103T000000Z-api1.0.0.dump.partial"
run backup_run
[[ $RC == 0 && "$(dumps | wc -l)" == 2 && ! -e "$B/clustereye-20200101T000000Z-api1.0.0.dump" ]] && ! compgen -G "$B/*.partial" >/dev/null
check "highest version used; stale partial file removed" $?
clear_dumps; touch "$B/clustereye-20200101T000000Z-api1.0.0.dump" "$B/clustereye-20200102T000000Z-api1.0.0.dump"
fake_dump 'exit 1'; run backup_run; [[ $RC == 1 && "$(dumps | wc -l)" == 2 ]]; check "a failed run keeps the earlier backups" $?
clear_dumps
# The other user's process writes without end, or never lets go of the pipe.
fake_dump 'head -c 30000000 /dev/zero'
export CE_BACKUP_FREE_BYTES=$((1073741824 + 4000000))
run backup_run; [[ $RC == 1 && "$OUT" == *"free space"* ]] && no_partial; check "a dump that would fill the disk is stopped" $?
unset CE_BACKUP_FREE_BYTES
# Something else fills the disk during the dump: df reports less from 3 s on.
shim() { mkdir -p "$T/shim"; printf '#!/bin/bash\n%s\n' "$2" > "$T/shim/$1"; chmod 0755 "$T/shim/$1"; }
unshim() { rm -rf /run/ce-test/shim; hash -r; }
shim df 'if [[ -e /run/ce-test/disk-full ]]; then echo "Avail Mounted"; echo "1000000000 /data"; else exec /usr/bin/df "$@"; fi'
fake_dump 'echo PGDMP; for _ in $(seq 250); do echo x; sleep 0.1; done'
(sleep 3; touch $T/disk-full) & t=$SECONDS
PATH="$T/shim:$PATH" run backup_run; wait
[[ $RC == 1 && $((SECONDS - t)) -lt 20 && "$OUT" == *"free space on /data"* ]] && no_partial; check "stopped when the disk runs full during the dump" $?
rm -f $T/disk-full; unshim
# A run that nobody watches has a limit, others have none.
fake_dump 'echo PGDMP; for _ in $(seq 80); do echo x; sleep 0.1; done'
clear_dumps; t=$SECONDS; CE_UNATTENDED=1 CE_BACKUP_LIMIT=3 run backup_run; t=$((SECONDS - t)); OUT+=" ($t s)"
[[ $RC == 1 && $t -lt 7 && "$OUT" == *"took longer than"* ]] && no_partial && ! pgrep -u clustereye pg_dump > /dev/null; check "unattended: stopped at the limit" $?
CE_BACKUP_LIMIT=3 run backup_run; [[ "$OUT" != *"took longer"* ]]; check "otherwise there is no limit" $?
fake_dump "$PGBIN/pg_dump \"\$@\"; setsid sleep 60 & exit 0"
t=$SECONDS; backup_run > "$T/out" 2>&1; RC=$?; t=$((SECONDS - t)); OUT="$(cat "$T/out") ($t s)"; pkill -u clustereye sleep
[[ $RC == 1 && $t -lt 30 ]] && no_partial; check "a process that keeps the pipe open does not hang the upgrade" $?
fake_dump 'echo "stdout is $(readlink /proc/$$/fd/1)" >&2; exit 1'
run backup_run; [[ "$OUT" == *"stdout is "* && "$OUT" != *partial* ]]; check "the unprivileged process never holds the backup file itself" $?

# ── Interrupting ────────────────────────────────────────────
interrupt() { # <name> <signal> <exit code>
  local pid t
  bash -c "$(declare -f lib); SRC=$SRC; lib eval 'rc=0; backup::run || rc=\$?; exit \$rc'; exit \$?" > "$T/out" 2>&1 & pid=$!
  for _ in $(seq 1 100); do pgrep -u clustereye pg_dump >/dev/null && compgen -G "$B/*.partial" >/dev/null && break; sleep 0.1; done
  sleep 1; t=$SECONDS
  kill "-$2" "$(pgrep -P $pid bash)"
  wait $pid; RC=$?; t=$((SECONDS - t)); OUT="$(cat "$T/out") (rc=$RC, $t s)"
  # backup::_stop takes up to 5 s, plus polling, and $SECONDS rounds by up to 1 s.
  [[ $RC == "$3" && $t -le 8 && "$OUT" == *interrupted* && "$OUT" != *"Command failed"* ]] && no_partial && ! pgrep -u clustereye pg_dump >/dev/null
  check "$1" $?
}
remove_fake; hold_lock 25
interrupt "TERM stops a real pg_dump that waits for a lock" TERM 143
[[ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'pg_dump'")" == 0 ]]; check "and the server's side of it" $?
sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep(25)%' AND pid <> pg_backend_pid()" >/dev/null; wait
fake_dump 'trap "" TERM; echo PGDMP; while :; do head -c 100000 /dev/urandom; sleep 0.1; done'
interrupt "TERM stops a pg_dump that ignores it" TERM 143
fake_dump 'echo PGDMP; kill -STOP $$; sleep 60'
interrupt "TERM stops a pg_dump that is suspended" TERM 143
# A signal after the dump: while the file is flushed, before and after the rename.
fake_dump "exec $PGBIN/pg_dump \"\$@\""
after_dump() { # runs backup::run with the shims; the code and the path in OUT
  t=$SECONDS; PATH="$T/shim:$PATH" run lib eval 'rc=0; backup::run || rc=$?; echo "rc=$rc path=$CE_BACKUP_PATH"'; t=$((SECONDS - t)); OUT="($t s, left: $(dumps)) $OUT"
}
shim sync 'kill -TERM $PPID; exec sleep 30'; after_dump; unshim
[[ "$OUT" == *interrupted*"rc=143 path=" && $t -lt 10 ]] && no_partial; check "TERM during sync: stopped at once, no backup" $?
pkill -x sleep
shim sync 'kill -TERM $PPID'; after_dump; unshim
[[ "$OUT" == *interrupted*"rc=143 path=" ]] && no_partial; check "TERM between sync and rename: no backup" $?
shim mv '/usr/bin/mv "$@"; rc=$?; [[ "$*" != *.partial* ]] || kill -TERM $PPID; exit $rc'; after_dump; unshim
[[ "$OUT" == *"[OK]"*"rc=143 path=$B/clustereye-"*.dump && "$OUT" != *interrupted* && "$(dumps | wc -l)" == 1 ]]; check "TERM after the rename: a finished backup, and the signal's code" $?
clear_dumps
shim sync 'exit 1'; after_dump; unshim
[[ "$OUT" == *"rc=1 path=" && "$OUT" == *"Could not store"* ]] && no_partial; check "failing sync: no backup" $?
# Root signals its own jobs only: a PID may belong to somebody else by now.
sleep 60 & victim=$!; echo $victim > "$T/victim"
run lib eval "backup::_stop $victim $T/victim"; kill -0 $victim 2>/dev/null; check "a process that is not our job is not signalled" $?
kill $victim; wait $victim 2>/dev/null

# Ctrl-C on a real terminal, and the progress line there.
fake_dump 'echo PGDMP; while :; do head -c 100000 /dev/urandom; sleep 0.1; done'
cat > "$T/ctrlc.py" <<'PY'
import os, pty, select, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", sys.argv[1]])
start, out, sent = time.time(), b"", 0
while time.time() - start < 60:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        out += data
    if not sent and time.time() - start > 14:
        os.write(fd, b"\x03")
        sent = time.time()
_, status = os.waitpid(pid, 0)
print(out.decode(errors="replace"))
print("code", status >> 8, "after", int(time.time() - sent), "s")
PY
{ declare -f lib; echo "SRC=$SRC"; echo 'trap : INT'
  echo "lib eval 'trap \"echo callers-trap\" INT; rc=0; backup::run || rc=\$?; trap -p INT; exit \$rc'; exit \$?"; } > "$T/ctrlc.sh"
run python3 "$T/ctrlc.py" "$T/ctrlc.sh"
[[ "$OUT" =~ "code 130 after "[0-6]" s" && "$OUT" == *interrupted* && "$OUT" == *"trap -- 'echo callers-trap' SIGINT"* ]] && no_partial; check "Ctrl-C stops the dump; the caller's trap is put back" $?
[[ "$OUT" =~ [0-9.]+(KiB|MiB)" written" ]]; check "size written so far shown on a terminal" $?
run cat /var/lib/clustereye-upgrade/status.json; [[ "$OUT" == *'"phase":"backup"'*" written"* ]]; check "and published in status.json" $?
remove_fake

# ── Connection settings ─────────────────────────────────────
settings DB_HOST=/tmp; run lib backup::check; [[ $RC == 0 ]]; check "socket directory accepted as host" $?
for bad in 'DB_HOST=-h evil' 'DB_HOST=127.0.0.1,10.0.0.1' 'DB_HOST=h sslmode=disable' 'DB_HOST=postgresql://x/y' 'DB_HOST=$(touch /run/ce-test/executed)' DB_HOST= \
           'DB_PORT=5433 x' DB_PORT=0 DB_PORT=99999 DB_PORT=-1 DB_USER= DB_USER=-x 'DB_USER=a b' 'DB_USER=a=b' 'DB_SSLMODE=disable host=evil' DB_SSLMODE=off; do
  settings "$bad"; check_fails "refused: $bad" "${bad%%=*}" secrets.env
done
[[ ! -e $T/executed ]]; check "nothing in the settings is executed" $?
settings DB_PORT= DB_SSLMODE=; check_fails "default port; the connection error is named" "127.0.0.1, port 5432" refused
settings 'DB_PASSWORD=wr$ng'; check_fails "wrong password: the server's message" "password authentication failed"
[[ "$OUT" != *'wr$ng'* ]]; check "and the password is not in it" $?
settings DB_PASSWORD=; check_fails "no password: an error, no prompt" password
for u in cluster-eye 'a$b' a@b-c; do
  sql "CREATE ROLE \"$u\" LOGIN SUPERUSER PASSWORD '$PW'" postgres
  settings "DB_USER=$u"; run lib backup::check; [[ $RC == 0 ]]; check "DB_USER=$u accepted" $?
done
# The API uses the database "clustereye" whatever DB_NAME says.
settings 'DB_NAME=dbname=x host=evil'; run backup_run
[[ $RC == 0 && "$OUT" == *DB_NAME* ]]; check "DB_NAME, which the API ignores, is not used; the admin is told" $?
mv "$ENVF" "$ENVF.away"; check_fails "secrets.env missing" secrets.env; mv "$ENVF.away" "$ENVF"
settings
PGHOST=10.9.9.9 PGHOSTADDR=10.9.9.9 PGSERVICE=nope PGOPTIONS='-c nonsense=1' PGUSER=x PGDATABASE=x run lib backup::check
[[ $RC == 0 ]]; check "PG* variables of root's environment are not used" $?
hba hostssl
check_fails "server that insists on TLS, sslmode=disable" "pg_hba.conf"
settings DB_SSLMODE=require; HOME=/root run lib backup::check; [[ $RC == 0 ]]; check "sslmode=require" $?
settings DB_SSLMODE=verify-ca; check_fails "verify-ca with a certificate of an unknown CA" "certificate verify failed"
install -d -o clustereye -g clustereye /var/lib/clustereye/.postgresql
install -m 0644 "$T/tls.crt" /var/lib/clustereye/.postgresql/root.crt
run lib backup::check; [[ $RC == 0 ]]; check "verify-ca with root.crt in clustereye's home" $?
echo broken > /var/lib/clustereye/.postgresql/root.crt; settings DB_SSLMODE=require; run lib backup::check; [[ $RC == 0 ]]; check "require: root.crt is not looked at, as by the API" $?
rm -r /var/lib/clustereye/.postgresql
# A private authority that only secrets.env names, as for the API.
install -m 0640 -g clustereye "$T/tls.crt" /etc/clustereye/ca.crt
for q in '' '"'; do settings DB_SSLMODE=verify-ca "PGSSLROOTCERT=$q/etc/clustereye/ca.crt$q"; run lib backup::check; [[ $RC == 0 ]]; check "verify-ca with PGSSLROOTCERT in secrets.env $q" $?; done
clear_dumps; backup_run > /dev/null; OUT="$(dumps)"; [[ "$OUT" == *.dump ]]; check "and the backup itself" $?
install -m 0600 "$T/tls.crt" /root/ca.crt; settings DB_SSLMODE=verify-ca PGSSLROOTCERT=/root/ca.crt
check_fails "a CA file that only root can read: refused, root does not read it for that user" "could not be read"; [[ "$OUT" != *BEGIN* ]]; check "and nothing of it is shown" $?
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=other -keyout /dev/null -out /etc/clustereye/other.crt 2>/dev/null; chmod 0644 /etc/clustereye/other.crt
settings DB_SSLMODE=verify-ca PGSSLROOTCERT=/etc/clustereye/other.crt; check_fails "another CA there" "certificate verify failed"
PGSSLROOTCERT=/etc/clustereye/ca.crt check_fails "root's own PGSSLROOTCERT does not count" "certificate verify failed"
rm /etc/clustereye/*.crt /root/ca.crt
hba host
# Accepts connections and never answers.
python3 -c 'import socket,time; s=socket.create_server(("127.0.0.1",5499)); time.sleep(120)' & silent=$!
settings DB_PORT=5499; sleep 0.5; t=$SECONDS
check_fails "a server that does not answer" 127.0.0.1; [[ $((SECONDS - t)) -le 35 ]]; check "fails within about 30 seconds" $?
kill $silent; settings

# ── Tools ───────────────────────────────────────────────────
for d in /usr/lib/postgresql/*/bin /usr/bin; do [[ ! -e $d/pg_dump ]] || mv "$d/pg_dump" "$d/pg_dump.away"; done
check_fails "no pg_dump" "pg_dump was not found on this server"
fake_dump 'exit 1' 9.2
check_fails "pg_dump older than the server: both versions named" "pg_dump 9.2" "PostgreSQL $MAJOR"
# Only newer ones: the nearest is used. Like a real one of 17 and later, its
# pg_restore sets a parameter that an older server does not know.
real=$PGBIN/pg_dump.away
fake_dump 'exit 1' 99.1
mkdir -p /usr/lib/postgresql/98; cp -P -R "$V" /usr/lib/postgresql/98/
N=/usr/lib/postgresql/98/bin
sed -i "s/99\.1/98.1/; s#^exit 1#exec $real \"\$@\"#" "$N/pg_dump"; rm "$N/pg_restore"
cat > "$N/pg_restore" <<SH
#!/bin/bash
if [[ " \$* " == *" -f - "* ]]; then $PGBIN/pg_restore "\$@" | sed '0,/^SET /s//SET transaction_timeout = 0;\n&/'; else exec $PGBIN/pg_restore "\$@"; fi
SH
chmod 0755 "$N/pg_restore"
clear_dumps; run lib eval 'backup::run && echo "path=$CE_BACKUP_PATH"'; F=$(sed -n 's/^path=//p' <<< "$OUT")
[[ $RC == 0 && "$OUT" == *"pg_dump 98.1, which is newer"*"PostgreSQL $MAJOR"*"BIN=$N"* ]]; check "only newer clients: the nearest is used, and the message says so" $?
documented "$F" "$N" 'createdb|transaction_timeout'
[[ $RC == 0 && -z "$OUT" && "$(sql 'SELECT count(*) FROM users' clustereye_restore) $(sql 'SELECT count(*) FROM brand_new_table' clustereye_restore)" == "500 40" ]]; check "the documented restore for a newer client" $?
for d in /usr/lib/postgresql/*/bin /usr/bin; do [[ ! -e $d/pg_dump.away ]] || mv "$d/pg_dump.away" "$d/pg_dump"; done
run backup_run; [[ $RC == 0 && "$OUT" != *newer* && "$OUT" != *"/98/"* && "$OUT" == *"BIN=$PGBIN" ]]; check "the server's own major version wins over newer ones" $?
remove_fake; rm -rf /usr/lib/postgresql/98
finish
