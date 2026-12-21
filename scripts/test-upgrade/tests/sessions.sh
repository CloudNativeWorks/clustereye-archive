#!/usr/bin/env bash
# A database change that goes on without its client: PostgreSQL ends a CREATE INDEX
# only when it is done, even when the API that began it is gone. Its lock would
# then keep the previous API from starting.
source /repo/scripts/test-upgrade/helpers.sh
start_database
U=/var/lib/clustereye-upgrade
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
start_site; publish 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1 CE_VERIFY_SLOW_LIMIT=25
sql() { (cd / && runuser -u postgres -- psql -XAtqh /tmp -p 5433 -d "${2:-clustereye}" -c "$1"); }
sql "CREATE FUNCTION slow(int) RETURNS int IMMUTABLE LANGUAGE plpgsql AS 'BEGIN PERFORM pg_sleep(600); RETURN \$1; END'; CREATE ROLE other LOGIN SUPERUSER"
building() { sql "SELECT count(*) FROM pg_stat_activity WHERE query LIKE 'CREATE INDEX%' AND state = 'active'"; }
end_all() { sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename IN ('clustereye', 'other')" > /dev/null; }
fresh() { end_all; install_old 1.6.81 1.6.90; sql 'ALTER TABLE users DROP COLUMN IF EXISTS seen'; state > "$T/before"; api_behaviour "$1" 1.6.82; api_behaviour alter 1.6.81; }
back() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; [[ $RC == 3 && "$(phase)" == rolled_back && "$(phase_message)" == "The previous version is running again"* && "$(served_api)" == *1.6.81* ]]; }
altered() { [[ "$(sql "SELECT count(*) FROM pg_attribute WHERE attrelid = 'users'::regclass AND attname = 'seen'")" == 1 ]]; }
background() { (setsid psql -Xq -h 127.0.0.1 -p 5433 "$@" > /dev/null 2>&1 &) ; }   # a client of another kind

# The statement really survives its client.
fresh index_hang; systemctl stop clustereye-api; fake_api 1.6.82 > /root/new-api; chmod 0755 /root/new-api; cp /root/new-api /usr/local/bin/clustereye-api
systemctl start clustereye-api; sleep 3; systemctl stop clustereye-api; sleep 1; [[ "$(building)" == 1 ]]; check "a CREATE INDEX goes on when its client and the API are gone" $?

fresh index; run bash "$PKG/upgrade.sh"
back && altered && [[ "$(building)" == 0 ]]; check "a failed upgrade ends it, so the previous version starts: exit 3" $?
[[ "$OUT" == *"left "*" sessions at work in the database"* ]]; check "and says so" $?

# Only what the API left.
fresh index
background -U other -d clustereye -c 'SELECT pg_sleep(301)'; background -U clustereye -d postgres -c 'SELECT pg_sleep(302)'
(exec 9<> <(:); setsid bash -c "{ echo 'SELECT 303;'; sleep 600; } | psql -Xq -h 127.0.0.1 -p 5433 -U clustereye -d clustereye" > /dev/null 2>&1 &)
sleep 1; ours="SELECT string_agg(pid::text, ',' ORDER BY pid) FROM pg_stat_activity WHERE query LIKE 'SELECT pg_sleep(30%' OR query = 'SELECT 303;'"
pids=$(sql "$ours"); run bash "$PKG/upgrade.sh"; OUT+=$'\n'"$pids / $(sql "$ours")"
back && [[ "$pids" == *,*,* && "$pids" == "$(sql "$ours")" ]]; check "sessions of another role, of another database and idle ones stay" $?

# Killed while the new API changes the database.
fresh index_hang; setsid bash "$PKG/upgrade.sh" > /dev/null 2>&1 &
for _ in $(seq 1 300); do [[ "$(building)" == 1 && -e $U/in-progress ]] && break; sleep 0.2; done
sleep 2; kill -KILL -- "-$!"; wait $! 2> /dev/null
[[ -e $U/in-progress && "$(building)" == 1 ]]; check "a killed script leaves it" $?
run bash "$PKG/upgrade.sh" --recover; back && altered && [[ "$(building)" == 0 ]]; check "--recover ends it and goes back: exit 3" $?

fresh index; run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --yes'
back && altered && [[ "$(building)" == 0 ]]; check "curl mode: the same" $?

# It must never stop the restore.
fresh crash; api_behaviour ok 1.6.81; sed -i 's/^DB_PORT=.*/DB_PORT=5999/' /etc/clustereye/secrets.env; state > "$T/before"
run bash "$PKG/upgrade.sh" --no-backup; back && [[ "$OUT" == *WARN*"could not be asked"* ]]; check "a database that cannot be reached: a warning, and the restore goes on" $?
python3 -c 'import socket, time; s = socket.create_server(("127.0.0.1", 5999)); time.sleep(600)' & silent=$!
SECONDS=0; run bash "$PKG/upgrade.sh" --no-backup; kill $silent; OUT+=$'\n'"$SECONDS s"; back && [[ "$OUT" == *WARN*"could not be asked"* && $SECONDS -lt 60 ]]; check "one that never answers: the same, after a short time" $?
fresh crash; api_behaviour ok 1.6.81; sed -i 's/^DB_PORT=.*/DB_PORT=x;y/' /etc/clustereye/secrets.env; state > "$T/before"
run bash "$PKG/upgrade.sh" --no-backup; back && [[ "$OUT" == *WARN*"DB_PORT"* ]]; check "settings that cannot be used: the same" $?
end_all
finish
