#!/usr/bin/env bash
# How long a restore waits for the previous API, which can need many minutes to
# start on a large database, and what counts as "starting" before an upgrade.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
start_site; publish 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1

fresh() { install_old 1.6.81 1.6.90; rm -rf /var/lib/clustereye-upgrade; state > "$T/before"; api_behaviour crash 1.6.82; }
old_api() { api_behaviour "$1" 1.6.81; echo "${2:-5}" > "$T/slow-start-seconds"; }   # from its next start on
# With a hard limit: a restore ignores every signal but KILL. Sets TOOK.
within() { local s="$1" t=$SECONDS; shift; run timeout -s KILL "$s" bash "$PKG/upgrade.sh" --no-backup "$@"; TOOK=$((SECONDS - t)); OUT+=$'\n'"(rc=$RC, $TOOK s)"; }
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }
back() { [[ $RC == 3 && "$(phase)" == rolled_back && "$(phase_message)" == "The previous version is running again"* && "$(served_api)" == *1.6.81* ]] && same; }
failed4() { [[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress ]] && same; }

# ── With the real limits ──
fresh; old_api slow 330
(unset CE_VERIFY_LIMIT CE_VERIFY_SCHEMA_LIMIT CE_VERIFY_SETTLE CE_VERIFY_PROBE CE_VERIFY_NGINX; within 900; printf '%s\n' "$RC" "$TOOK" > "$T/rc"; echo "$OUT" > "$T/out")
{ read -r RC; read -r TOOK; } < "$T/rc"; OUT=$(cat "$T/out")
back && [[ $TOOK -ge 330 ]]; check "real limits, old API that needs 5.5 minutes to start: exit 3" $?
[[ "$(grep -c 'Still waiting ([1-5] min): the API runs but does not answer yet.*up to 30 minutes' <<< "$OUT")" == 5 ]]; check "each minute a line says for what it waits, and for how long" $?

# ── What ends it ──
export CE_VERIFY_LIMIT=5 CE_VERIFY_SLOW_LIMIT=600 CE_VERIFY_TELL=2
fresh; old_api slow 12; within 90; back; check "the same with short limits" $?
fresh; old_api crash; within 60; failed4 && [[ "$OUT" == *"The previous version does not work: the API keeps crashing"* ]]; check "old API in a crash loop: ends as early as before" $?
fresh; old_api slow_crash 8; within 60; failed4 && [[ "$OUT" == *"The previous version does not work: the API does not stay up"* ]]; check "old API that crashes after the normal limit: ends with its first restart" $?
fresh; old_api slow_crash 3; within 60; failed4; check "and one that crashes before it: the normal limit" $?
fresh; old_api health_flap; CE_VERIFY_SETTLE=5 within 60; failed4; check "old API that answers, but is not healthy: the normal limit" $?
fresh; old_api wrong_version; api_behaviour hang 1.6.82; CE_VERIFY_SCHEMA_LIMIT=3 within 60; failed4; check "old API that answers as another version: the normal limit" $?
fresh; old_api slow_unready 9; CE_VERIFY_SLOW_LIMIT=10 within 90; back; check "its port opens just before the time is up, and it is healthy after it: still 5 minutes for the rest" $?
fresh; old_api hang; CE_VERIFY_SLOW_LIMIT=12 within 60; failed4 && [[ $TOOK -ge 12 ]]; check "old API that never answers: the longer limit holds" $?
fresh; old_api hostile_phase; CE_VERIFY_SLOW_LIMIT=12 within 90; failed4; check "also with an endless phase file" $?

# ── Before the upgrade ──
M="The previous files are back, but the API does not"
fresh; api_behaviour crash 1.6.81; systemctl restart clustereye-api; sleep 1
(until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; old_api hang) & within 60; wait $!
[[ $RC == 3 && "$(phase_message)" == "$M run, as before the upgrade"* ]] && same; check "old API down before: the normal limit" $?
starting() { fresh; old_api "$@"; systemctl restart clustereye-api; : > "$T/systemctl.log"; }
starting slow 14; within 90
back && grep -qx api=starting $U/previous/served && [[ "$OUT" == *"does not answer yet"* && "$OUT" != *"did not work before"* ]]; check "API still starting before the upgrade: not taken for broken, and gets its time again" $?
starting hang; CE_VERIFY_SLOW_LIMIT=12 within 90
[[ $RC == 3 && "$(phase_message)" == "$M answer, as before the upgrade"* && "$(tail -n 2 <<< "$OUT")" == *"$M answer"* ]] && same; check "one that never answers: put back, and not reported as running" $?
# Only that is the state before. Everything else is a restore that failed.
not_as_before() { # <name> <reason>
  failed4 && [[ "$OUT" == *"The previous version does not work: $2"* && "$OUT" == *"api log line"* && "$OUT" == *"database backup"* && "$OUT" != *"as before the upgrade"* ]]; check "starting before, then $1: exit 4, in-progress stays, with the log and the backups" $?
}
then_old() { (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; eval "$1") & }   # once the new API starts
fake journalctl <<< 'echo "api log line"'
starting hang; then_old 'api_behaviour crash 1.6.81'; within 90; wait $!; not_as_before "a crash loop" "the API keeps crashing"
run bash "$PKG/upgrade.sh" --recover; failed4; check "--recover while it still crashes: 4 again" $?
old_api slow 8; run bash "$PKG/upgrade.sh" --recover; back; check "--recover when it works: exit 3, the previous version runs" $?
starting hang; then_old 'old_api slow_crash 8'; within 90; wait $!; not_as_before "a crash after the normal limit" "the API does not stay up"
starting hang; then_old 'old_api health_flap'; CE_VERIFY_SETTLE=5 within 90; wait $!; not_as_before "an unhealthy answer" "the API does not report that it is healthy"
api_behaviour ok 1.6.81; run bash "$PKG/upgrade.sh" --recover; back; check "--recover: continues" $?
# Somebody stops the service while the restore waits.
starting hang; (until [[ "$(grep -c '^start clustereye-api' "$T/systemctl.log")" -ge 2 ]]; do sleep 0.1; done; sleep 2; systemctl stop clustereye-api) & within 90; wait $!; not_as_before "a stopped service" "the API service has stopped"
api_behaviour hang 1.6.81; CE_VERIFY_SLOW_LIMIT=12 run bash "$PKG/upgrade.sh" --recover; [[ $RC == 3 && "$(phase_message)" == "$M answer, as before the upgrade"* ]] && same; check "--recover, and it is starting as before: exit 3" $?
starting hang; then_old 'old_api slow_crash 15'; CE_VERIFY_SLOW_LIMIT=12 CE_VERIFY_SETTLE=6 within 90; wait $!; not_as_before "a crash while only nginx is still checked" "the API "
starting hang; then_old 'old_api slow 15'; CE_VERIFY_SLOW_LIMIT=12 CE_VERIFY_SETTLE=6 within 90; wait $!; back; check "and one that answers just then: running again" $?
no_fakes
starting hang; api_behaviour ok 1.6.82; within 90; [[ $RC == 0 && "$(served_api)" == *1.6.82* ]]; check "and an upgrade can repair it" $?
# Cut off before anything was replaced, and the API has answered since.
starting slow 14; cut_off systemctl 'stop\ clustereye-api*' bash "$PKG/upgrade.sh" --no-backup; wait_http http://127.0.0.1:8080/health
[[ $RC == 137 && -e $U/in-progress ]] && grep -qx api=starting $U/previous/served; check "cut off with an API that was starting" $?
: > "$T/systemctl.log"; run bash "$PKG/upgrade.sh" --recover
back && ! grep -qE '^(stop|start|restart) clustereye-api' "$T/systemctl.log"; check "--recover: the API that answers by now is not restarted" $?
starting hang; run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --ui-version=1.6.91'
[[ $RC == 1 && "$OUT" == *"does not answer yet"*"Start again when"* ]] && ! grep -q '^stop clustereye-api' "$T/systemctl.log" && same; check "UI only meanwhile: refused, says to wait" $?

# ── The same sign of life in an upgrade ──
fresh; api_behaviour slow_schema 1.6.82; echo 7 > "$T/slow-schema-seconds"; within 60
[[ $RC == 0 && "$OUT" == *"Still waiting (0 min): the API is changing the database"* ]]; check "during a schema change" $?
finish
