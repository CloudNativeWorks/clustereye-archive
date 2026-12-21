#!/usr/bin/env bash
# The helper for upgrades from the UI: what installs and removes it, a run that
# it starts, and the recovery at boot. tests/install.sh and tests/uninstall.sh
# look at it as well. systemd itself does not run here.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
UNITS=/etc/systemd/system
IN=/var/lib/clustereye/upgrade
P=/usr/share/clustereye/upgrade-status
WEB=/usr/share/clustereye/web
BIN=/usr/local/bin/clustereye-api
ID=0123456789abcdef0123456789abcdef
touch "$T/no-helper.1.6.81" "$T/no-helper.1.6.80"
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
NEXT=/root/pkg-next; make_package "$NEXT" 1.6.83 1.6.92
start_site; publish 1.6.82 1.6.91; publish 1.6.80 1.6.89
export CE_VERIFY_SETTLE=1

fresh() { install_old 1.6.81 1.6.90; state > "$T/before"; }
upgrade() { run bash "$PKG/upgrade.sh" --no-backup "$@"; }
piped() { run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- "$@"' piped "$@"; }
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }
new_served() { [[ "$(served_api)" == *'"1.6.82"'* && "$(served_ui)" == *'"1.6.91"'* ]]; }
old_served() { [[ "$(served_api)" == *'"1.6.81"'* && "$(served_ui)" == *'"1.6.90"'* ]]; }
units() { (cd $UNITS && ls -d clustereye-upgrade* 2>/dev/null | tr '\n' ' '); }
installed() {
  [[ "$(units)" == "clustereye-upgrade-recover.service clustereye-upgrade.path clustereye-upgrade.service " && "$(cat $U/helper-version)" == 1 \
     && "$(stat -c '%U:%G %a' $UNITS/clustereye-upgrade* $U/helper-version $U/backup-exclude.txt | sort -u)" == "root:root 644" \
     && "$(stat -c '%U:%G %a' $IN)" == "clustereye:clustereye 700" ]] && cmp -s $U/backup-exclude.txt "$SRC/lib/backup-exclude.txt"
}
missing() { [[ -z "$(units)" && ! -e $U/helper-version ]]; }
# As boot does it: the conditions, the command and the environment of the unit.
R=$UNITS/clustereye-upgrade-recover.service
starts() { local f; for f in $(sed -n 's/^ConditionPathExists=|//p' $R); do [[ ! -e $f ]] || return 0; done; return 1; }
would_recover() { starts && [[ -e $U/in-progress && -e $U/package/upgrade.sh ]]; }
as_unit() { eval "env -C / -i ${UNIT_ENV[*]@Q} $(sed -n "s/^$1=//p" $R)"; }
boot() {
  local x; UNIT_ENV=(PATH="$PATH"); while IFS= read -r x; do UNIT_ENV+=("$x"); done < <(env | grep '^CE_[A-Z_]*=' | grep -v '^CE_RUN_ID')
  rm -f /run/ce-test/helper-runs; starts || { OUT="the unit's conditions are not met"; RC=99; return; }
  systemctl start nginx; systemctl start clustereye-api
  as_unit ExecStartPre; run as_unit ExecStart; as_unit ExecStopPost; SETTLED=$(cat "$T/helper-runs" 2>/dev/null | wc -l)
}
# As the helper starts an upgrade.
ui_run() { # <package> [arguments]
  local v=(HOME=/root LANG=C.UTF-8 CE_UNATTENDED=1 CE_RUN_ID=$ID); while IFS= read -r x; do v+=("$x"); done < <(env | grep '^CE_[A-Z_]*=')
  mkdir -p -m 0700 $U/run; cp -R "$1" $U/run/$ID; chmod 0700 $U/run/$ID; shift
  "${UI_WITH:-run}" "${UI_ARGS[@]}" bash -c 'exec env -C / -i PATH="$PATH" "$@"' ui_run "${v[@]}" /bin/bash $U/run/$ID/upgrade.sh "$@"
  rm -rf /var/lib/clustereye-upgrade/run
}
UI_ARGS=()
public() { sed -n 's/^{"format":1,"phase":"\([a-z_]*\)","exit_code":\([0-9a-z]*\),"updated_at":"[^"]*"}$/\1 \2/p' $P/$ID.json; }
run_id() { sed -n 's/^.*,"run_id":"\([^"]*\)"}$/\1/p' $U/status.json; }

# ── Installed ──
fresh; upgrade; [[ $RC == 0 && "$OUT" != *WARN* ]] && installed; check "an upgrade with a package installs the helper" $?
OUT=$(cat "$T/systemctl.log"); awk '/daemon-reload/ { r = NR } /reset-failed.*clustereye-upgrade.path/ { f = NR } /^enable/ && /clustereye-upgrade.path/ && /clustereye-upgrade-recover.service/ { e = NR } /^start clustereye-upgrade.path$/ { s = NR } END { exit !(r && r < f && f < s && r < e && e < s) }' <<< "$OUT"; check "read by systemd, enabled, and the path unit started" $?
! grep -qE '^(stop|restart|try-restart|kill|start|disable).*clustereye-upgrade(-recover)?\.service' <<< "$OUT"; check "neither service is started, stopped or restarted" $?
[[ -z "$(find $UNITS $U -name '*.tmp')" ]]; check "no temporary file left" $?
grep -q '^After=.* postgresql.service' $R && ! grep -q 'postgresql-' $R; check "after PostgreSQL" $?
sed -i 's/ postgresql\.service/ postgresql-16.service/' $UNITS/clustereye-api.service; run lib helper::install; grep -q '^After=.* postgresql-16.service' $R && ! grep -q ' postgresql.service' $R; check "under the name that the API's unit has" $?
sed -i 's/ postgresql-16\.service//' $UNITS/clustereye-api.service; run lib helper::install; ! grep -q postgresql $R && grep -qx 'After=network-online.target' $R; check "none for a database on another server" $?
cp "$SRC/templates/clustereye-api.service" $UNITS/; run lib helper::install
run "$(PATH=/usr/bin:/bin command -v systemd-analyze)" verify $UNITS/clustereye-upgrade.path $UNITS/clustereye-upgrade.service $R
[[ $RC == 0 ]] && ! grep -q clustereye-upgrade <<< "$OUT"; check "systemd-analyze verify accepts the three units" $?
S=$UNITS/clustereye-upgrade.service; pre=$(sed -n 's/^ExecStartPre=//p' $S | head -n 1)
$pre; a=$?; fake_api 1.6.81 > "$T/old-api"; ${pre/$BIN/$T/old-api}; b=$?; OUT="$pre: $a $b"; [[ $a == 0 && $b != 0 && "$pre" == *" $BIN" ]]; check "an API without the subcommand is never started as root" $?
grep -qx 'ExecStart=/usr/local/bin/clustereye-api upgrade-helper' $S && grep -qx 'After=.*clustereye-upgrade-recover.service.*' $S && grep -qx 'OnFailure=clustereye-upgrade-recover.service' $S && ! grep -qE '^(OnFailure|Requires|BindsTo|Requisite)=' $R; check "it waits for a recovery, and a helper that was killed starts one, once" $?
[[ "$(grep -lx 'TimeoutStopSec=45min' $S $R | wc -l)" == 2 ]]; check "both have time to put the previous version back when they are stopped" $?
# At a shutdown systemd stops a unit only when all that are ordered after it have
# ended. The script waits for "systemctl stop", so its services must not be.
! grep -hE '^(After|Wants|Requires)=.*(clustereye-api|nginx|clustereye-upgrade\.path|multi-user)' $S $R; check "neither service is ordered after what the script stops" $?
w=$(sed -n 's/^ExecStartPre=//p' $R); grep -qxF "ExecStartPre=$w" $S; check "both wait for the start of the API and nginx themselves" $?
echo '31 clustereye-api.service start waiting' > "$T/jobs"; (sleep 2; echo '40 clustereye-api.service stop waiting' > "$T/jobs") & t=$SECONDS; run timeout 20 bash -c "$w"
[[ $RC == 0 && $((SECONDS - t)) -ge 2 && $((SECONDS - t)) -lt 8 ]]; check "as long as one of them has a start job" $?
rm "$T/jobs"; run timeout 5 bash -c "$w"; [[ $RC == 0 ]]; check "not at all without one" $?

fresh; piped --yes --api-version=1.6.82 --ui-version=1.6.91; [[ $RC == 0 && "$OUT" != *WARN* ]] && installed; check "so does an upgrade from the archive" $?
run lib helper::install; [[ $RC == 0 ]] && installed; check "a second time: the same" $?

# ── Not installed, removed ──
fresh; api_behaviour crash 1.6.82; upgrade; [[ $RC == 3 ]] && missing && same; check "not after an upgrade that went back" $?
fresh; upgrade; sum() { (cd $UNITS && sha256sum clustereye-upgrade* $U/helper-version $U/backup-exclude.txt); }; sum > "$T/sum"; echo '# new' >> "$NEXT/templates/clustereye-upgrade.path"
api_behaviour crash 1.6.83; run bash "$NEXT/upgrade.sh" --no-backup; sed -i '$ d' "$NEXT/templates/clustereye-upgrade.path"; api_behaviour ok 1.6.83
sum | cmp -s "$T/sum" - && installed; check "a later one that went back leaves the units as they were" $?
: > "$T/systemctl.log"; piped --api-version=1.6.80; OUT+=$(cat "$T/systemctl.log"); [[ $RC == 0 && "$(served_api)" == *1.6.80* ]] && missing && grep -q '^stop --no-block clustereye-upgrade.path' "$T/systemctl.log"; check "an API without the subcommand from the archive: the helper is removed" $?
[[ -d $IN ]] && ! grep -qE '^stop .*\.service' <(grep clustereye-upgrade "$T/systemctl.log"); check "and nothing else" $?
: > "$T/systemctl.log"; run lib helper::remove; [[ $RC == 0 && -z "$OUT" && ! -s "$T/systemctl.log" ]]; check "nothing there: nothing to remove" $?

# ── It cannot be installed ──
fresh; mkdir -p $UNITS/clustereye-upgrade.path/x; upgrade
[[ $RC == 0 && "$(phase)" == "done" && "$OUT" == *WARN*"--recover"* && "$OUT" == *"Upgrade complete"* && ! -e $U/helper-version ]] && new_served; check "a failure is a warning, the upgrade stands" $?
rm -r $UNITS/clustereye-upgrade.path; run bash "$PKG/upgrade.sh" --recover; [[ $RC == 0 ]] && installed; check "--recover tries it again" $?

# ── The folder of the user clustereye ──
for c in link linked-folder file fifo root-folder; do
  fresh; mkdir -p /root/behind $U; echo precious > /root/behind/file; chmod 0750 /root/behind; chmod 0600 /root/behind/file
  case $c in
    link) runuser -u clustereye -- ln -s /root/behind/file $IN ;;
    linked-folder) runuser -u clustereye -- ln -s /root/behind $IN ;;
    file) runuser -u clustereye -- touch $IN ;;
    fifo) runuser -u clustereye -- mkfifo $IN ;;
    root-folder) mkdir $IN; touch $IN/x ;;
  esac
  fake_api 1.6.82 > $BIN; run timeout 60 bash -c "$(declare -f lib); SRC=$SRC; lib helper::install"
  [[ $RC == 0 ]] && installed && [[ "$(stat -c '%U:%G %a' /root/behind /root/behind/file)" == $'root:root 750\nroot:root 600' && "$(ls /root/behind)" == file ]]; check "$c in the place of the folder: root changes nothing behind it" $?
done
runuser -u clustereye -- touch $IN/package.ceupdate; run lib helper::install; [[ -e $IN/package.ceupdate ]]; check "a folder that is right stays, with its files" $?

# ── The order on the disk ──
fresh; mkdir $U; fake_api 1.6.82 > $BIN; for c in sync mv; do real=$(type -P $c); fake $c <<< "exec $real \"\$@\""; done
fake_log > /dev/null; run lib helper::install; fake_log > "$T/calls"; no_fakes; OUT=$(cat "$T/calls")
awk '/^sync .*clustereye-upgrade.path/ { a = NR } /^mv .*\/clustereye-upgrade.path$/ { b = NR } /^sync .*\/etc\/systemd\/system( |$)/ { c = NR } /^mv .*helper-version$/ { d = NR } END { exit !(a && a < b && b < c && c < d) }' "$T/calls" \
  && [[ "$(tail -n 1 "$T/calls")" == "sync -- $U" ]]; check "the units are on disk before helper-version says that they are there" $?

# ── A run from the UI ──
fresh; upgrade; m=$(sum); : > "$T/systemctl.log"
(while :; do public 2>/dev/null; sleep 0.1; done > "$T/public") & watcher=$!
ui_run "$NEXT" --no-backup; sleep 0.5; kill $watcher; wait $watcher 2>/dev/null
[[ $RC == 0 && "$(public)" == "done 0" && "$(phase) $(run_id)" == "done $ID" && "$(served_api)" == *1.6.83* && "$(sum)" == "$m" && ! -e $U/package ]] && installed; check "a run from the UI: done, in both files" $?
OUT=$(uniq "$T/public" | tr '\n' ' '); [[ "$OUT" == "verify null "*"install null "*"check null "*"done 0 " ]]; check "with each step in the public one" $?
OUT=$(cat "$T/systemctl.log"); ! grep -E '^(stop|restart|try-restart|kill|disable)' <<< "$OUT" | grep -q clustereye-upgrade; check "it does not touch its own service" $?
fresh; api_behaviour crash 1.6.82; ui_run "$PKG" --no-backup; [[ $RC == 3 && "$(public)" == "rolled_back 3" && "$(run_id)" == "$ID" ]] && missing && old_served; check "one that went back" $?
going_back_fails() { (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & WATCHER=$!; }
fresh; api_behaviour crash 1.6.82; going_back_fails; ui_run "$PKG" --no-backup; wait $WATCHER
C="sudo bash $U/package/upgrade.sh --recover"
[[ $RC == 4 && "$(public)" == "failed 4" && "$OUT" == *"$C"* && "$OUT" != *"$U/run/"*"--recover"* && ! -e $U/package/api && ! -e $U/package/ui ]]; check "exit code 4: names a command that is still there" $?
api_behaviour ok 1.6.81; run ${C#sudo }; [[ $RC == 3 && "$(public)" == "rolled_back 3" && ! -e $U/package ]] && old_served && same; check "which puts the previous version back" $?

# ── A power failure ──
half() { cut_off mv '*/web.new?*' "$@"; }     # the new API is in place, the new UI is not
whole() { cut_off rm '*/in-progress' "$@"; }  # the new version runs
unit() { cp "$SRC/templates/clustereye-upgrade-recover.service" $UNITS/; }   # of an earlier upgrade
for c in sync mv; do real=$(type -P $c); fake $c <<< "exec $real \"\$@\""; done
fresh; fake_log > /dev/null; upgrade; fake_log > "$T/calls"; no_fakes; OUT=$(grep -v status.json "$T/calls" | cut -c 1-300)
awk -v p=$U/package '$1 == "sync" && index($0, p "/upgrade.sh") && index($0, p "/lib/rollback.sh") { a = NR } $0 == "sync -- '$U'" && a && !b { b = NR } $1 == "mv" && /in-progress$/ { m = NR } END { exit !(a && b && b < m) }' "$T/calls"; check "the package is on disk before in-progress is" $?

fresh; unit; upgrade; ! starts; check "after a good upgrade boot recovers nothing" $?
fresh; unit; half bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 137 ]] && boot; [[ $RC == 3 && "$(phase) $(run_id)" == "rolled_back " && ! -e $U/package && ! -e $U/in-progress ]] && old_served && same; check "cut off over SSH, halfway: boot puts the previous version back" $?
fresh; unit; whole bash "$PKG/upgrade.sh" --no-backup; rm -rf /root/moved; mv "$PKG" /root/moved; boot; mv /root/moved "$PKG"
[[ $RC == 0 && "$(phase)" == "done" && ! -e $U/package ]] && new_served && installed; check "cut off when the new version ran: boot finishes it, with the helper, from the copy alone" $?
rm "$T/no-helper.1.6.81"   # from here on the old version has the helper too
UI_WITH=half; fresh; unit; ui_run "$PKG" --no-backup; [[ $RC == 137 && "$(public)" == "install null" ]] && boot
[[ $RC == 3 && $SETTLED == 1 && "$(phase) $(run_id) $(public)" == "rolled_back $ID rolled_back 3" ]] && old_served && same; check "a run from the UI: undone, under its own id" $?
UI_WITH=whole; fresh; unit; ui_run "$PKG" --no-backup; k=$RC; [[ $RC == 137 ]] && boot
[[ $k == 137 && $RC == 0 && "$(phase) $(run_id) $(public)" == "done $ID done 0" ]] && new_served && installed; check "or finished" $?
grep -qx 'SuccessExitStatus=3' $R; check "exit code 3 is a success for the unit" $?

# Again, during the recovery; then the previous version does not start.
fresh; unit; UI_WITH=half; ui_run "$PKG" --no-backup; UI_WITH=run
cut_off mv '*/web.restore?*' bash $U/package/upgrade.sh --recover; [[ $RC == 137 ]] && would_recover; check "power fails during the recovery: the next boot recovers again" $?
api_behaviour crash 1.6.81; boot; [[ $RC == 4 && $SETTLED == 1 && "$(phase) $(run_id) $(public)" == "failed $ID failed 4" && "$OUT" == *"$C"* ]] && would_recover; check "the previous version does not start: 4, and the boot after that tries again" $?
api_behaviour ok 1.6.81; boot; [[ $RC == 3 ]] && old_served && same && ! would_recover; check "which works" $?

# What the helper left in helper.json, when no request can come any more.
touch $U/helper.json; boot; [[ $RC == 0 && -z "$OUT" && $SETTLED == 1 ]] && old_served; check "nothing to recover: the helper records that its run was cut off" $?
mkdir -p $IN; touch $IN/request.json; boot; [[ $RC == 0 && $SETTLED == 0 ]]; check "with a request it is not needed: that starts the other unit" $?
rm $IN/request.json; touch "$T/no-helper.1.6.79"; fake_api 1.6.79 > $BIN; rm "$T/no-helper.1.6.79"; systemctl stop clustereye-api; UNIT_ENV=(PATH="$PATH"); rm -f /run/ce-test/helper-runs; run timeout 5 bash -c "$(declare -f as_unit); $(declare -p UNIT_ENV R); as_unit ExecStopPost"; [[ $RC == 0 && ! -e $T/helper-runs ]]; check "an API without the subcommand is not started here either" $?

# Another upgrade begins: over SSH, which must not carry the id of the first.
UI_WITH=half; fresh; unit; ui_run "$PKG" --no-backup; UI_WITH=run; run bash "$NEXT/upgrade.sh" --no-backup
[[ $RC == 0 && "$OUT" == *"previous version is back"* && "$(phase)$(run_id)" == "done" && "$(public)" == "rolled_back 3" && "$(served_api)" == *1.6.83* ]]; check "an upgrade over SSH first undoes it, each under its own id" $?
# From the UI: what happens to the first is not reported under the id of the second,
# which has one end, its own. Every version of the public files is recorded.
OLD=$ID NEW=fedcba9876543210fedcba9876543210
seen() { sed -n "s/^$1 "'{"format":1,"phase":"\([a-z_]*\)","exit_code":\([0-9a-z]*\),.*/\1 \2/p' "$T/public-log" | uniq | tr '\n' ' '; }
recorded() { # and with $T/fail-versions, installed-versions cannot be written once
  fake mv <<SH
case "\${!#}" in */installed-versions) if rm $T/fail-versions 2>/dev/null; then exit 1; fi ;; esac
$(type -P mv) "\$@"; r=\$?
case "\${!#}" in */upgrade-status/*.json) echo "\$(basename "\${!#}" .json) \$(cat "\${!#}")" >> $T/public-log ;; esac
exit \$r
SH
}
first() { no_fakes; fresh; unit; : > "$T/public-log"; recorded; ID=$OLD UI_WITH=$1; ui_run "$PKG" --no-backup; UI_WITH=run; [[ $RC == 137 ]]; }   # cut off
first_ssh() { no_fakes; fresh; unit; : > "$T/public-log"; recorded; "$1" bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 137 ]]; }
second() { ID=$NEW; ui_run "$NEXT" --no-backup; OUT+=$'\n'"old: $(seen $OLD)"$'\n'"new: $(seen $NEW)"; }
one_end() { [[ "$(seen $NEW)" == "$1"*"$2 " && "$(seen $NEW)" != *" "[034]" "*[a-z]* ]]; }   # <first phase> <the end>
last() { [[ "$(phase) $(run_id) $(public)" == "$1 $NEW $1 $2" ]] && grep -q "\"exit_code\":$2," $U/status.json; }
first whole && second; [[ $RC == 0 && "$(seen $OLD)" == *"done 0 " ]] && one_end "verify null" "done 0" && last "done" 0; check "the first is finished: both have their own end" $?
first half && second; [[ $RC == 0 && "$(seen $OLD)" == *"rolling_back null rolled_back 3 " ]] && one_end "verify null" "done 0" && last "done" 0; check "the first is undone: the same" $?
first whole && api_behaviour crash 1.6.83 && second; [[ $RC == 3 && "$(seen $OLD)" == *"done 0 " ]] && one_end "verify null" "rolled_back 3" && last rolled_back 3; check "finished, and the second goes back: never done" $?
first_ssh whole && second; [[ $RC == 0 && "$(cut -d' ' -f1 "$T/public-log" | sort -u)" == "$NEW" ]] && one_end "verify null" "done 0"; check "the first was over SSH: it is reported under no id" $?
first half && api_behaviour crash 1.6.81 && second; [[ $RC == 4 && "$(seen $OLD)" == *"failed 4 " && "$(seen $NEW)" == "failed 4 " ]] && last failed 4 && grep -qx "run_id=$OLD" $U/in-progress; check "the first cannot be undone: failed, 4 for the second as well" $?
[[ "$(phase_message)" == *"this upgrade did not begin"* && "$OUT" == *"sudo bash $U/package/upgrade.sh --recover"* ]]; check "which says that it did not begin, and the command is there" $?
api_behaviour ok 1.6.81; boot; [[ $RC == 3 && "$(phase) $(run_id)" == "rolled_back $OLD" && "$(seen $OLD)" == *"rolled_back 3 " && "$(seen $NEW)" == "failed 4 " ]] && old_served; check "boot undoes the first, under its id" $?
first_ssh half && api_behaviour crash 1.6.81 && second; [[ $RC == 4 && "$(seen $NEW)" == "failed 4 " && "$OUT" == *"sudo bash $U/package/upgrade.sh --recover"* ]] && last failed 4 && would_recover; check "the same when the first was over SSH" $?
first half && api_behaviour crash 1.6.81; ID=$OLD; run bash "$NEXT/upgrade.sh" --no-backup; [[ $RC == 4 && "$(phase) $(run_id) $(public)" == "failed $OLD failed 4" ]]; check "the second over SSH: the status stays that of the first" $?
first whole; touch "$T/fail-versions"; second; [[ $RC == 3 && ! -e $T/fail-versions && "$(seen $OLD)" == *"rolled_back 3 " && "$(seen $NEW)" == "rolled_back 3 " ]] && last rolled_back 3 && old_served; check "finishing the first fails, and it is undone: the second ends with 3" $?
no_fakes; ID=$OLD

# ── The server shuts down ──
# TERM, and nothing can be started any more. The API was up or down before.
shut_down() { (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; sleep 1; touch "$T/shutdown"; systemctl stop clustereye-api; systemctl stop nginx; pkill -TERM -of "$U/run/$ID/upgrade.sh") & WATCHER=$!; }
for before in up down; do
  fresh; unit; [[ $before == up ]] || systemctl stop clustereye-api; api_behaviour hang 1.6.82; : > "$T/systemctl.log"; shut_down
  t=$SECONDS; CE_VERIFY_LIMIT=90 CE_VERIFY_SLOW_LIMIT=90 ui_run "$PKG" --no-backup; t=$((SECONDS - t)); wait $WATCHER; OUT+=$'\n'"$t s"
  [[ $RC == 4 && $t -lt 45 && "$(public)" == "failed 4" ]] && would_recover; check "a shutdown, API $before before: ends soon, in-progress stays" $?
  rm "$T/shutdown"; boot; [[ $RC == 3 && ! -e $U/in-progress ]] && old_served && same; check "and the next boot puts the previous version back" $?
done

UI_WITH=half; fresh; unit; ui_run "$PKG" --no-backup; UI_WITH=run
piped --recover; [[ $RC == 3 && ! -e $U/package ]] && old_served && same; check "--recover from the archive" $?
mkdir -p $U/package; touch $U/package/upgrade.sh; half bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --api-version=1.6.82 --ui-version=1.6.91'
[[ $RC == 137 && -e $U/in-progress && ! -e $U/package ]]; check "scripts of an earlier package never recover an upgrade from the archive" $?

# ── Boot and an administrator at the same moment ──
fresh; unit; half bash "$PKG/upgrade.sh" --no-backup; systemctl start clustereye-api
bash "$PKG/upgrade.sh" --no-backup > "$T/ssh" 2>&1 & ssh=$!
bash $U/package/upgrade.sh --recover > "$T/boot" 2>&1; b=$?; wait $ssh; s=$?; OUT="boot $b, ssh $s"$'\n'"$(cat "$T/boot" "$T/ssh")"
[[ "$(cat "$T/boot" "$T/ssh" | grep -c 'Putting the previous version back')" == 1 ]] && { [[ $b == 3 && $s == 1 ]] || [[ $b != 3 && $s == 0 ]]; } && [[ ! -e $U/in-progress ]] && { old_served || new_served; }; check "one of them recovers, the other is refused: undone once" $?
fresh; unit; half bash "$PKG/upgrade.sh" --no-backup; exec 8>> $U/lock; flock 8; boot; flock -u 8; exec 8>&-
[[ $RC == 1 && "$OUT" == *"Another upgrade is running"* && -e $U/in-progress ]] && would_recover; check "while another run has the lock: refused, and nothing is removed" $?
rm -f "$T"/no-helper.*
finish
