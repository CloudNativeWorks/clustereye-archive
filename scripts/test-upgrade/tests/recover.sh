#!/usr/bin/env bash
# upgrade.sh --recover, and the backup from before the first failed attempt.
# tests/faults.sh also runs --recover after a kill at every step.
source /repo/scripts/test-upgrade/helpers.sh
start_database
U=/var/lib/clustereye-upgrade
WEB=/usr/share/clustereye/web
BIN=/usr/local/bin/clustereye-api
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
NEXT=/root/pkg-next; make_package "$NEXT" 1.6.83 1.6.92
start_site; publish 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1

fresh() { install_old 1.6.81 1.6.90; state > "$T/before"; }
upgrade() { run bash "$PKG/upgrade.sh" "$@"; }
recover() { run bash "$NEXT/upgrade.sh" --recover; }   # of another version, which must not be installed
piped() { run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- "$@"' piped "$@"; }
stopped() { grep -q '^stop clustereye-api' "$T/systemctl.log"; }
new_served() { [[ "$(served_api)" == *'"1.6.82"'* && "$(served_ui)" == *'"1.6.91"'* ]]; }
old_served() { [[ "$(served_api)" == *'"1.6.81"'* && "$(served_ui)" == *'"1.6.90"'* ]]; }
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }
clean() { [[ ! -e $U/in-progress && ! -e $U/package && "$(ls -d $WEB* $BIN*)" == "$BIN"$'\n'"$WEB" ]]; }
no_upgrade() { [[ "$OUT" != *"Upgrade complete"* && "$OUT" != *"Upgrading ClusterEye"* && "$OUT" != *"Package verified"* ]]; }
half() { cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh"; }   # before the new API starts
whole() { cut_off rm '*/in-progress' bash "$PKG/upgrade.sh"; }         # the new version runs

# ── Nothing to recover ──
fresh; recover
[[ $RC == 0 && "$OUT" == *"Nothing to recover"* && ! -e $U/status.json ]] && no_upgrade && ! stopped && old_served && same; check "nothing to recover: exit 0, says so, changes nothing" $?
upgrade; cp $U/status.json "$T/status"; : > "$T/systemctl.log"; recover
[[ $RC == 0 ]] && cmp -s "$T/status" $U/status.json && ! stopped && new_served; check "after a good upgrade: status.json stays as it is" $?
sed -i 's/"phase":"done"/"phase":"check"/' $U/status.json; recover
[[ $RC == 0 && "$(phase)" == done && "$(cat $U/status.json)" == *'"from_api_version":"1.6.81"'*'"backup_path":"/'* ]]; check "upgrade complete, cut off before status.json said so: now it does" $?
fresh; cut_off mv '*.dump.partial*' bash "$PKG/upgrade.sh"; [[ $RC == 137 && "$(phase)" == backup ]]; check "cut off during the backup" $?
recover; [[ $RC == 0 && "$(phase)" == failed && "$(phase_message)" == *"cut off before anything was changed"* ]] && old_served && same; check "recover: nothing to do, and status.json no longer says that a backup runs" $?

fresh; mkdir -p $U; printf '{"format":1,"phase":"done","exit_code":0,"message":"old","api_version":"1.6.81","ui_version":"1.6.90"}\n' > $U/status.json.done
cut_off mv '*.dump.partial*' bash "$PKG/upgrade.sh"; [[ $RC == 137 && ! -e $U/status.json.done ]]; check "the prepared end of an earlier run is gone when a run begins" $?
: > $U/status.json; recover; [[ $RC == 0 && ! -e $U/status.json && "$OUT" == *"not known how the last upgrade ended"* ]]; check "so an empty status.json is not filled from it" $?

fresh; mkdir $WEB.old; echo mine > $WEB.old/x; recover; [[ $RC == 0 && -e $WEB.old/x && "$OUT" != *WARN* ]]; check "nothing to recover: a folder of the administrator's stays" $?
systemctl stop clustereye-api; recover; [[ $RC == 0 && "$OUT" == *WARN*"systemctl status clustereye-api"*"journalctl -u clustereye-api"* ]]; check "nothing to recover, but the API is down: says so" $?

# As a power failure can leave it: status.json empty, the old files still there.
old_files() { compgen -G '/etc/clustereye/nginx-*.inc' || ls -d /etc/clustereye/tls 2>/dev/null; }
fresh; cut_off mv '*/status.json' bash "$PKG/upgrade.sh"   # the first one; nothing was changed
recover; [[ $RC == 0 ]] && same; check "cut off at the first status: nothing changed" $?
fresh; whole; rm $U/in-progress; mv $U/installed-versions.new $U/installed-versions 2>/dev/null; : > $U/status.json; recover
[[ $RC == 0 && "$(phase)" == done && "$OUT" == *"Installed: api 1.6.82, ui 1.6.91"* && "$OUT" != *"before anything was changed"* ]] && new_served; check "complete, status.json empty: says done, not that nothing was changed" $?
[[ -z "$(old_files)" && -s /etc/clustereye/tls-MOVED.txt && ! -e /etc/nginx/clustereye/tls/.upgrade-unfinished ]]; check "and removes the old includes and the old certificate folder" $?
recover; [[ $RC == 0 && "$(phase)" == done && "$OUT" != *WARN* ]]; check "again: nothing more" $?
runuser -u clustereye -- mkdir /etc/clustereye/tls; recover; [[ $RC == 0 && -d /etc/clustereye/tls && "$OUT" == *"/etc/clustereye/tls is still there"* ]]; check "a certificate folder that is not the upgrade's copy: left, and said" $?
fresh; api_behaviour crash 1.6.82; upgrade; recover; [[ $RC == 0 && "$(phase)" == rolled_back ]] && same; check "after an upgrade that was undone: the old files stay" $?

# ── Undone ──
fresh; half; [[ $RC == 137 && -e $U/in-progress ]]; check "cut off before the new API started" $?
: > "$T/curl.log"; recover
[[ $RC == 3 && "$(phase)" == rolled_back && "$OUT" == *"The previous version is back"* ]] && no_upgrade && old_served && same && clean; check "undone: exit 3, the previous version runs, no upgrade started" $?
[[ ! -s $T/curl.log ]]; check "nothing was downloaded" $?
[[ "$(cat $U/status.json)" == *'"api_version":"1.6.82"'*'"from_api_version":"1.6.81"'* ]]; check "status.json names the versions of the interrupted upgrade" $?
recover; [[ $RC == 0 && "$(phase)" == rolled_back ]]; check "again: exit 0, the phase stays" $?
fresh; whole; api_behaviour crash 1.6.82; systemctl restart clustereye-api; recover
[[ $RC == 3 && "$(phase)" == rolled_back ]] && old_served && same; check "new version complete but does not work: undone" $?

# ── Finished ──
fresh; whole; [[ $RC == 137 && -e $U/in-progress ]]; check "cut off when the new version ran" $?
: > "$T/systemctl.log"; recover
[[ $RC == 0 && "$(phase)" == done && "$(marker)" == "api=1.6.82 ui=1.6.91 " && "$OUT" == *"interrupted upgrade is now complete"* ]] && no_upgrade && ! stopped && new_served && clean; check "finished: exit 0, not the version of the package that was used" $?

# ── Going back fails ──
fresh; half; api_behaviour crash 1.6.81; recover
[[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress ]] && no_upgrade; check "going back fails: exit 4" $?
[[ "$OUT" == *"$NEXT/upgrade.sh --recover"* && "$OUT" == *UPGRADE.md* && "$OUT" != *data-only* ]]; check "and names the command and UPGRADE.md" $?
api_behaviour ok 1.6.81; recover; [[ $RC == 3 ]] && old_served && same && clean; check "repaired: exit 3" $?

# ── Curl mode ──
fresh; piped --recover; [[ $RC == 0 && "$OUT" == *"Nothing to recover"* ]] && ! stopped; check "curl mode: nothing to recover" $?
fresh; half; piped --recover; [[ $RC == 3 ]] && no_upgrade && old_served && same; check "curl mode: undone" $?
fresh; half; api_behaviour crash 1.6.81; piped --recover; [[ $RC == 4 && "$OUT" == *"curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | sudo bash -s -- --recover"* ]]; check "curl mode: exit 4 names its command" $?

# ── Refused ──
fresh; half; state > "$T/half"
for o in --yes -y --no-backup --api-version=1.6.82 --ui-version=1.6.91 --api-version=; do
  for order in 1 2; do
    if [[ $order == 1 ]]; then upgrade --recover "$o"; else upgrade "$o" --recover; fi
    [[ $RC == 1 && "$OUT" == *"--recover"* && -e $U/in-progress ]] && state | cmp -s "$T/half" -; check "--recover with $o ($order): refused" $?
  done
done
exec 8>> $U/lock; flock 8; cp $U/status.json "$T/status"; recover; flock -u 8; exec 8>&-
[[ $RC == 1 && "$OUT" == *"Another upgrade is running"* && -e $U/in-progress ]] && cmp -s "$T/status" $U/status.json; check "while an upgrade runs: refused" $?
run runuser -u nobody -- bash "$SRC/upgrade.sh" --recover; [[ $RC == 1 && "$OUT" == *root* ]]; check "not root: refused" $?

# ── The backup from before the first attempt ──
dumps() { ls $U/backups; }
attempts() { fresh; api_behaviour crash 1.6.82; upgrade; FIRST=$(dumps); }   # one that fails
attempts; for _ in 1 2 3; do upgrade; done
OUT="$(dumps)"; [[ $RC == 3 && -n "$FIRST" && -e "$U/backups/$FIRST" && "$(dumps | wc -l)" == 3 ]]; check "four failed attempts: the first backup is still there, three in all" $?
: > "$T/systemctl.log"
(until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & watcher=$!
upgrade; wait $watcher
LAST=$(dumps | tail -n 1)
[[ $RC == 4 && "$OUT" == *"$U/backups/$FIRST"* && "$OUT" == *"$U/backups/$LAST"* && "$FIRST" != "$LAST" ]]; check "exit 4 names the backup from before the first attempt, too" $?
api_behaviour ok 1.6.81; recover; [[ $RC == 3 && -e "$U/backups/$FIRST" ]]; check "--recover deletes none" $?
api_behaviour ok 1.6.82; upgrade; [[ $RC == 0 && "$(dumps | wc -l)" == 3 && -e "$U/backups/$FIRST" ]]; check "then a good upgrade: it keeps the first one as well" $?
GOOD=$(dumps | tail -n 1)
run bash "$NEXT/upgrade.sh"; OUT+=$'\n'"$(dumps)"; [[ $RC == 0 && "$(dumps | wc -l)" == 2 && -e "$U/backups/$GOOD" ]]; check "the next upgrade: two again" $?
# One that failed in January, three in June, the first of which damages the data.
attempts; JAN=$(age_backup "$FIRST" 3600)
upgrade; JUNE=$(dumps | tail -n 1); upgrade
: > "$T/systemctl.log"
(until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & watcher=$!
upgrade; wait $watcher; LAST=$(dumps | tail -n 1)
[[ $RC == 4 && "$(dumps | wc -l)" == 3 && -e "$U/backups/$JUNE" && ! -e "$U/backups/$JAN" && "$OUT" != *"$JAN"* ]]; check "January and June: exit 4 does not name January, and June's first is there" $?
when() { sed -E 's/clustereye-(....)(..)(..)T(..)(..).*/\1-\2-\3 \4:\5 UTC/' <<< "$1"; }
[[ "$(grep -F "$JUNE" <<< "$OUT")" == *"$(when "$JUNE")"*"before the first"* && "$(grep -F "$LAST" <<< "$OUT")" == *"$(when "$LAST")"*"this upgrade"* && "$OUT" == *"from before the first attempt that failed"* ]]; check "each with its date, what it is, and the rule" $?
age_backup "$LAST" 72 > /dev/null; recover; [[ $RC == 4 && "$(grep -F "$JUNE" <<< "$OUT")" == *"before the first"* ]]; check "also three days later" $?
echo garbage > $U/in-progress; recover; [[ $RC == 4 && "$OUT" != *"made no database backup"* && "$OUT" == *"$U/backups/$JUNE"* && "$OUT" == *"not known"* ]]; check "damaged in-progress: the backups are named all the same" $?
api_behaviour ok 1.6.81; recover; [[ $RC == 3 ]]; check "and it can still be repaired" $?

attempts; piped --ui-version=1.6.91; [[ $RC == 0 && "$(served_ui)" == *1.6.91* ]]; check "a UI-only upgrade after a failed attempt" $?
for _ in 1 2 3; do upgrade; done; OUT="$(dumps)"; [[ -e "$U/backups/$FIRST" && "$(dumps | wc -l)" == 3 ]]; check "does not end the series" $?
attempts; api_behaviour ok 1.6.82; piped --yes; [[ $RC == 0 ]]; check "a success in curl mode" $?
OUT="$(cat $U/first-backup)"; [[ -n "$OUT" && "$OUT" != *"$FIRST"* ]]; check "counts as a success as well" $?
finish
