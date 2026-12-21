#!/usr/bin/env bash
# upgrade.sh from beginning to end: package mode, and curl mode where it differs
# from tests/curl-mode.sh. See tests/faults.sh for kill -9.
source /repo/scripts/test-upgrade/helpers.sh
start_database
U=/var/lib/clustereye-upgrade
WEB=/usr/share/clustereye/web
BIN=/usr/local/bin/clustereye-api
CONF=/etc/nginx/conf.d/clustereye.conf
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
start_site; publish 1.6.82 1.6.91

fresh() { install_old 1.6.81 1.6.90; rm -rf /var/lib/clustereye-upgrade; state > "$T/before"; }
upgrade() { run bash "$PKG/upgrade.sh" "$@"; }
# With a hard limit: a restore ignores every signal but KILL.
within() { local s="$1"; shift; run timeout -s KILL "$s" bash "$PKG/upgrade.sh" "$@"; }
# Longer than the fake systemd waits before it starts the API again.
export CE_VERIFY_SETTLE=1
piped() { run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- "$@"' piped "$@"; }
stopped() { grep -q '^stop clustereye-api' "$T/systemctl.log"; }
new_served() { [[ "$(served_api)" == *'"1.6.82"'* && "$(served_ui)" == *'"1.6.91"'* ]]; }
old_served() { [[ "$(served_api)" == *'"1.6.81"'* && "$(served_ui)" == *'"1.6.90"'* ]]; }
clean() { # nothing staged or half done is left
  [[ ! -e $U/in-progress && ! -e $U/package && ! -e $U/previous.new && "$(ls -d $WEB* $BIN*)" == "$BIN"$'\n'"$WEB" ]]
}
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }
restored() { # exit 3 and exactly what was there before
  [[ $RC == 3 && "$OUT" != *"Upgrade complete"* && "$(phase)" == rolled_back ]] && clean && old_served && same
}
refused() { # exit 1, nothing changed, the API never stopped
  [[ $RC == 1 && "$OUT" != *"Command failed"* && "$OUT" != *"Upgrade complete"* && "$(phase)" == failed ]] \
    && clean && ! stopped && old_served && same && [[ ! -e /etc/nginx/clustereye/tls ]]
}

# ── Success ──
fresh; cp $BIN "$T/old-api"; upgrade
[[ $RC == 0 && "$OUT" == *"Upgrade complete"* && "$OUT" != *"[ERR]"* && "$OUT" != *"Command failed"* ]]; check "package upgrade: exit 0" $?
new_served && clean; check "new versions served, nothing left over" $?
[[ "$(marker)" == "api=1.6.82 ui=1.6.91 " && "$(phase)" == done ]]; check "marker and status.json updated" $?
[[ "$OUT" == *"collection pauses"* ]] && awk '/collection pauses/ { p = NR } /API binary installed/ { s = NR } END { exit !(p && p < s) }' <<< "$OUT"
check "says beforehand that data collection pauses" $?
cmp -s "$T/old-api" $U/previous/clustereye-api && grep -q "1.6.90" $U/previous/web/config.js && [[ "$(stat -c '%U %a' $U/previous)" == "root 700" ]]; check "previous/ holds the old version, for root only" $?
B=$(compgen -G "$U/backups/*.dump"); [[ -s "$B" && "$(cat $U/status.json)" == *"\"backup_path\":\"$B\""* ]]; check "database backed up" $?
[[ ! -e /etc/clustereye/tls ]] && ! compgen -G '/etc/clustereye/nginx-*.inc' >/dev/null; check "old certificate folder and includes removed" $?
: > "$T/systemctl.log"; upgrade
[[ $RC == 1 && "$OUT" == *"already installed"* && "$(phase)" == failed ]] && ! stopped && new_served; check "the same package again: refused" $?
run bash "$PKG/upgrade.sh" --api-version=1.6.82; [[ $RC == 1 && "$OUT" == *"package"* ]]; check "version flags with a package: an error" $?
piped --no-backup --yes; [[ $RC == 1 && "$OUT" == *"--no-backup"* ]]; check "--no-backup without a package: an error" $?

fresh; echo 8 > "$T/slow-schema-seconds"; api_behaviour slow_schema 1.6.82
(while :; do phase 2>/dev/null; sleep 0.3; done > "$T/phases") & watcher=$!
CE_VERIFY_LIMIT=4 upgrade; kill $watcher
[[ $RC == 0 && "$OUT" == *"changing the database"* ]] && new_served && grep -qx schema "$T/phases"; check "slow schema change: waited for, and shown in status.json" $?

# ── Failure ──
fresh; api_behaviour crash 1.6.82; upgrade
restored && [[ "$OUT" == *"keeps crashing"* ]]; check "new API crashes: exit 3, everything byte-identical" $?
[[ ! -e $U/installed-versions && "$(phase_message)" == *"keeps crashing"* ]]; check "no marker for the failed version; status.json says why" $?
upgrade; restored; check "a second failed upgrade restores the same" $?
cmp -s $BIN $U/previous/clustereye-api; check "and previous/ still holds the good version" $?
api_behaviour ok 1.6.82; upgrade; [[ $RC == 0 ]] && new_served && [[ ! -e /etc/clustereye/tls ]]; check "then a good one works" $?

fresh; api_behaviour hang 1.6.82; CE_VERIFY_LIMIT=4 CE_VERIFY_SCHEMA_LIMIT=5 upgrade
restored; check "new API hangs: restored" $?
fresh; echo 2 > "$T/slow-schema-seconds"; api_behaviour schema_crash 1.6.82; upgrade
restored && [[ "$OUT" == *"keeps crashing"* ]]; check "schema change fails: the restart count notices, whatever the phase file says" $?
fresh; api_behaviour wrong_version 1.6.82; CE_VERIFY_LIMIT=4 upgrade; restored; check "another version answers: restored" $?
fresh; api_behaviour hostile_phase 1.6.82; CE_VERIFY_LIMIT=4 CE_VERIFY_SCHEMA_LIMIT=6 upgrade; restored; check "endless phase file: the limits hold" $?
fresh; api_behaviour crash 1.6.82; api_behaviour stale_schema 1.6.81
systemctl restart clustereye-api; wait_http http://127.0.0.1:8080/health
upgrade; restored; check "old API that leaves \"schema\" in the phase file: restored" $?

make_bad() { # <dir> <command on $SRC>: a signed package made from changed scripts
  cp -R "$SRC" "$T/src.keep"; eval "$2"; make_package "$1" 1.6.82 1.6.91
  rm -rf /run/ce-test/standalone; mv "$T/src.keep" "$SRC"
}
make_bad /root/pkg-nginx 'echo "bogus_directive on;" >> "$SRC/templates/nginx-locations.inc"'
fresh; run bash /root/pkg-nginx/upgrade.sh
restored && [[ "$OUT" == *bogus_directive* ]] && /usr/sbin/nginx -t 2>/dev/null; check "rendered nginx configuration invalid: the original one is back" $?
run bash -c "! compgen -G '$CONF.restore*'"; check "no temporary nginx file left" $RC
make_bad /root/pkg-noui 'sed -i "/mv -T .*FRONTEND_DEST.*\.new/s/mv -T/false/" "$SRC/lib/download.sh"'
fresh; run bash /root/pkg-noui/upgrade.sh; restored; check "UI swap fails halfway: restored" $?

# ── Signals ──
signalled() { # <signal> <when: a pattern in systemctl.log, or "backup">
  local pid i
  env --default-signal=INT bash "$PKG/upgrade.sh" > "$T/out" 2>&1 & pid=$!  # "&" ignores INT
  for ((i = 0; i < 300; i++)); do
    if [[ "$2" == backup ]]; then [[ "$(phase 2>/dev/null)" == backup ]] && break
    else grep -q "$2" "$T/systemctl.log" && break; fi
    sleep 0.1
  done
  kill "-$1" $pid; wait $pid; RC=$?; OUT=$(cat "$T/out")
}
for s in HUP INT TERM; do
  fresh; api_behaviour hang 1.6.82
  signalled $s '^start clustereye-api'
  restored; check "SIG$s after the switch: restored" $?
done
fresh
signalled HUP backup; { refused || { [[ $RC == 0 ]] && new_served; }; }; check "SIGHUP around the backup: refused with nothing changed" $?
[[ $RC != 1 || -z "$(compgen -G "$U/backups/*.partial")" ]]; check "no partial backup left" $?
# The terminal goes away: nothing can be printed any more.
fresh; api_behaviour crash 1.6.82
bash "$PKG/upgrade.sh" 2>&1 | head -n 3 > /dev/null; RC=${PIPESTATUS[0]}; OUT=""
restored; check "output closed early: still restored" $?

# ── Refused before anything is changed ──
fresh; sed -i '/^DB_PORT=/d; $ a DB_PORT=5999' /etc/clustereye/secrets.env; state > "$T/before"; upgrade
refused && [[ "$OUT" == *"--no-backup"* ]]; check "backup impossible: refused, names --no-backup" $?
upgrade --no-backup; [[ $RC == 0 && -z "$(ls $U/backups 2>/dev/null)" ]] && new_served; check "--no-backup: upgrades without one" $?
fresh; CE_FREE_BYTES=50000000 upgrade; refused && [[ "$OUT" == *"free space"* ]]; check "too little space: refused" $?
fresh; chown nobody /etc/clustereye/tls/server.key; state > "$T/before"; upgrade; refused && [[ -z "$(ls $U/backups 2>/dev/null)" ]]; check "unusable certificate: refused before the backup" $?
for m in $WEB $WEB/assets $BIN; do
  fresh; { cat /proc/self/mountinfo; echo "99 1 0:1 / $m rw - ext4 /dev/x rw"; } > "$T/mountinfo"
  CE_MOUNTINFO="$T/mountinfo" upgrade; refused && [[ "$OUT" == *"mount point"* ]]; check "mount point at $m: refused" $?
done
fresh; touch "$T/nginx-test-fails"; upgrade; rm /run/ce-test/nginx-test-fails; refused && [[ "$OUT" == *"nginx -t"* ]]; check "nginx configuration invalid before: refused" $?
fresh; sed -i '/JWT_SECRET/d' /etc/clustereye/secrets.env; state > "$T/before"; CE_FREE_BYTES=1 upgrade; refused; check "a weak JWT key is not replaced by a refused upgrade" $?
upgrade; [[ $RC == 0 && "$(lib secrets::get JWT_SECRET_KEY)" =~ ^[0-9a-f]{64}$ ]]; check "but by the upgrade" $?
fresh; echo "# x" >> "$PKG/lib/nginx.sh"; upgrade; sed -i '$ d' "$PKG/lib/nginx.sh"; refused; check "changed package: refused" $?
fresh; sed -i 's/1.6.90/1.6.92/' $WEB/config.js; state > "$T/before"; upgrade; refused && [[ "$OUT" == *older* ]]; check "older UI in the package: refused" $?

fresh; mkdir -p $U; exec 8>> $U/lock; flock 8; upgrade; flock -u 8; exec 8>&-
[[ $RC == 1 && "$OUT" == *"Another upgrade is running"* && ! -e $U/status.json ]] && ! stopped && same; check "second run at the same time: refused, its status.json untouched" $?

# ── Old server below the tested version ──
ROLLBACK_FLOOR=1.6.82 make_package /root/pkg-floor 1.6.83 1.6.91
fresh; run bash /root/pkg-floor/upgrade.sh
[[ $RC == 0 && "$(grep WARN <<< "$OUT")" == *1.6.81*1.6.82* ]]; check "installed API below the rollback floor: warns, naming both, and goes on" $?

# ── Server in an unusual state ──
fresh; api_behaviour crash 1.6.81; systemctl restart clustereye-api; sleep 1; upgrade
[[ $RC == 0 ]] && new_served; check "installed API broken: the upgrade repairs it" $?
fresh; api_behaviour crash; systemctl restart clustereye-api; sleep 1; within 90
[[ $RC == 3 && "$OUT" == *"did not work before the upgrade either"* && "$OUT" != *"version is back:"* ]] && same && clean; check "both broken: files restored, says the old one was broken before" $?
M="The previous files are back, but the API does not run, as before the upgrade"
[[ "$(phase)" == rolled_back && "$(phase_message)" == "$M"* && "$(tail -n 1 <<< "$OUT")" == *"$M"* ]]; check "status.json and the last line do not claim that it runs" $?
broken_again() { [[ $RC == 3 && "$(phase)" == rolled_back && "$(phase_message)" == "$M"* && ! -e $U/in-progress ]] && same && clean; }
fresh; api_behaviour crash; systemctl restart clustereye-api; sleep 1; CE_VERIFY_SETTLE=2 within 90
broken_again; check "both broken, settle time longer than the restart delay: the restore ends" $?
fresh; echo 5 > "$T/restart-delay"; api_behaviour crash; systemctl restart clustereye-api; sleep 1
(unset CE_VERIFY_LIMIT CE_VERIFY_SCHEMA_LIMIT CE_VERIFY_SETTLE CE_VERIFY_PROBE CE_VERIFY_NGINX; within 300 --no-backup; echo "$RC" > "$T/rc"; echo "$OUT" > "$T/out"); RC=$(cat "$T/rc"); OUT=$(cat "$T/out")
broken_again; check "the same with the real limits and RestartSec" $?
fresh; api_behaviour crash 1.6.82; api_behaviour flap 1.6.81; systemctl stop clustereye-api; CE_VERIFY_SETTLE=5 within 120
broken_again; check "old API answers between two crashes: not reported as running" $?
fresh; api_behaviour flap 1.6.82; CE_VERIFY_SETTLE=5 within 120
restored && [[ "$OUT" == *"keeps crashing"* ]]; check "new API answers between two crashes: restored" $?
fresh; api_behaviour health_flap 1.6.82; CE_VERIFY_SETTLE=5 CE_VERIFY_LIMIT=8 within 120
restored; check "new API that is healthy only now and then, with \"schema\" in the phase file: restored" $?
fresh; api_behaviour crash 1.6.82; api_behaviour health_flap 1.6.81; systemctl stop clustereye-api; CE_VERIFY_SETTLE=5 CE_VERIFY_LIMIT=8 within 120
broken_again; check "old API like that, down before: the restore ends and does not report it as running" $?
fresh; api_behaviour crash 1.6.82; systemctl stop clustereye-api; : > "$T/systemctl.log"; upgrade
restored && [[ "$(phase_message)" == "The previous version is running again"* ]]; check "API only stopped before: restored, probed and reported as running" $?
fresh; api_behaviour crash 1.6.82; api_behaviour slow_schema 1.6.81; echo 4 > "$T/slow-schema-seconds"; systemctl restart clustereye-api; upgrade
restored && [[ "$OUT" != *"does not work at the moment"* ]]; check "API restarting at that moment: not taken for broken" $?
fresh; sed -i 's/listen 443 ssl http2;/listen 127.0.0.1:8443 ssl http2 default_server;\n    listen 127.0.0.1:9443 ssl;/; s/listen 80 http2/listen 127.0.0.1:8080/; s/server_name _/server_name ce.example.com/' $CONF
sed -i 's/listen 127.0.0.1:8080/listen 8088/' $CONF
printf 'server { listen 8443 ssl; server_name other; ssl_certificate %s; ssl_certificate_key %s; return 404; }\n' "$T/tls.crt" "$T/tls.key" > /etc/nginx/conf.d/aaa.conf
systemctl stop nginx; systemctl start nginx   # loaded, or the reload would be rejected
upgrade; [[ $RC == 0 ]] && grep -qx ' *listen 127.0.0.1:8443 default_server ssl http2;' $CONF && grep -qx ' *listen 127.0.0.1:9443 ssl http2;' $CONF && grep -qE '^ *listen 8088 http2;' $CONF \
  && ! grep -qE 'listen (443|80) ' $CONF; check "changed ports and addresses kept, and used for the check" $?
rm -f /etc/nginx/conf.d/aaa.conf
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=wrong.example -keyout "$T/x.key" -out "$T/x.crt" 2>/dev/null
fresh; export http_proxy=http://127.0.0.1:1 https_proxy=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1; upgrade; unset http_proxy https_proxy HTTPS_PROXY
[[ $RC == 0 ]]; check "a proxy in root's environment does not matter" $?

# ── nginx does not load the configuration ──
hold_port
for mode in package --api-version=1.6.82 --ui-version=1.6.91; do
  fresh; other_site; state > "$T/before"
  if [[ $mode == package ]]; then upgrade; else piped $mode; fi
  restored && [[ "$OUT" == *"nginx did not load the new configuration"* ]]; check "reload rejected ($mode): restored" $?
  rm /etc/nginx/conf.d/zzz.conf
done
after_start() { (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.05; done; "$@") & }
fresh; api_behaviour crash 1.6.82; after_start other_site; upgrade; rm /etc/nginx/conf.d/zzz.conf
[[ $RC == 4 && "$(phase)" == failed && "$OUT" == *"nginx still runs with the new configuration"* ]] && same; check "reload rejected in the restore: exit 4, and says so" $?
api_behaviour ok 1.6.82; upgrade; [[ $RC == 0 ]] && new_served && clean; check "and the next run restores, then upgrades" $?
free_port

# ── Commands that fail ──
failing() { # <command> <pattern> <message> <times>: fails after the start of the new API
  mkdir -p "$T/failing"; rm -f /run/ce-test/failing/*; echo "$4" > "$T/failing/left"
  cat > "$T/failing/$1" <<SH
#!/bin/bash
left=\$(cat $T/failing/left)
case "\$*" in $2) if grep -q '^start clustereye-api' $T/systemctl.log && (( left > 0 )); then
  ls -d $U/package/api $U/package/ui >> $T/failing/package 2>/dev/null
  echo \$((left - 1)) > $T/failing/left; echo "$1: $3" >&2; exit 1; fi ;; esac
exec $(command -v "$1") "\$@"
SH
  chmod 0755 "$T/failing/$1"
}
fresh; api_behaviour wrong_version 1.6.82; after_start eval "echo 1 > $T/stop-fails"; CE_VERIFY_LIMIT=4 upgrade; restored; check "stopping the API fails once in the restore: restored" $?
fresh; api_behaviour wrong_version 1.6.82; after_start eval "echo 99 > $T/stop-fails"; CE_VERIFY_LIMIT=4 upgrade
[[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress ]]; check "stopping it always fails: exit 4" $?
rm /run/ce-test/stop-fails; api_behaviour ok 1.6.82; upgrade; [[ $RC == 0 && "$OUT" == *"version is back:"* ]] && new_served && clean; check "the next run stops the new API, restores and upgrades" $?

fresh; api_behaviour crash 1.6.82; failing cp '*previous/clustereye-api*' "No space left on device" 1; PATH="$T/failing:$PATH" upgrade
[[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress && "$OUT" == *"No space left"* && "$OUT" != *"all in place"* ]]; check "disk full in the restore: exit 4" $?
[[ ! -s $T/failing/package && ! -e $BIN.restore && ! -e $BIN.new ]]; check "the package had been deleted before, to make room" $?
api_behaviour ok 1.6.82; upgrade; [[ $RC == 0 && "$OUT" == *"version is back:"* ]] && new_served && clean; check "room again: the next run restores and upgrades" $?
fresh; after_start mkdir $U/installed-versions.tmp $U/status.json.tmp; upgrade
[[ $RC == 0 && "$(marker)" == "api=1.6.82 ui=1.6.91 " && "$(phase)" == done ]] && new_served; check "disk full after the switch: marker and status were prepared, the upgrade stands" $?

# ── A restore that fails ──
fresh; api_behaviour crash 1.6.82; (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & upgrade; wait $!
B=$(compgen -G "$U/backups/*.dump")
[[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress && "$OUT" != *"Upgrade complete"* ]]; check "old version does not start either: exit 4" $?
[[ "$(grep -F "$B (" <<< "$OUT")" == *"made by this upgrade)"* && "$OUT" == *"$PKG/upgrade.sh --recover"* && "$OUT" != *data-only* && "$OUT" == *"$U/previous"* && "$OUT" == *"systemctl status"* ]]; check "names the backup, the snapshot and the next commands" $?
cmp -s "$T/before" <(state); check "and the files are back all the same" $?
api_behaviour ok 1.6.82; : > "$T/systemctl.log"; upgrade
[[ $RC == 4 && "$(phase)" == failed && -e $U/in-progress && "$OUT" != *"Update package"*verified* ]]; check "next run cannot restore either: exit 4, no new upgrade" $?
cmp -s $BIN $U/previous/clustereye-api; check "and the snapshot is kept" $?
api_behaviour ok 1.6.81; upgrade; [[ $RC == 0 && ! -e $U/in-progress ]] && new_served; check "old API repaired: the next run restores, then upgrades" $?

# ── Left half-switched by a power failure ──
fresh; upgrade; cp -a $U/previous "$T/good"; install_old 1.6.81 1.6.90; state > "$T/before"
mkdir -p $U; cp -a "$T/good" $U/previous; printf 'components=api ui\n' > $U/in-progress
fake_api 1.6.82 > $BIN; mv $WEB $WEB.old; mkdir $WEB.new; echo half > $WEB.new/index.html; rm $CONF
systemctl stop clustereye-api; : > "$T/systemctl.log"
upgrade; [[ $RC == 0 && "$(phase)" == done ]] && new_served && clean; check "half-switched tree: restored first, then upgraded" $?
awk '/previous version is back/ { r = NR } /Package verified/ { p = NR } END { exit !(r && r < p) }' <<< "$OUT"; check "in that order" $?
cmp -s "$T/good/clustereye-api" $U/previous/clustereye-api && grep -q 1.6.90 $U/previous/web/version.json; check "previous/ never holds the half-switched version" $?

# ── Cut off after the new version ran ──
finished() { [[ $RC == 0 && "$OUT" == *"interrupted upgrade is now complete"* && "$OUT" != *"version is back:"* && "$(phase)" == done ]] && clean; }
FLAG='*/in-progress'
fresh; cut_off rm "$FLAG" bash "$PKG/upgrade.sh"; [[ $RC == 137 && -e $U/in-progress && "$(phase)" != done ]]; check "status.json does not say done while in-progress exists" $?
sed -i 's/listen 443 ssl http2;/&\n    listen 127.0.0.1:9443 ssl http2;/' $CONF; cp $CONF "$T/edited"; systemctl reload nginx
api_behaviour crash 1.6.81; : > "$T/systemctl.log"; CE_UNATTENDED=1 upgrade --no-backup
finished && ! stopped && new_served && cmp -s $CONF "$T/edited" && [[ "$(marker)" == "api=1.6.82 ui=1.6.91 " && ! -e /etc/clustereye/tls ]]; check "healthy new version: the upgrade is finished, not undone" $?
fresh; cut_off rm "$FLAG" bash "$PKG/upgrade.sh"; upgrade; B=$(compgen -G "$U/backups/*.dump")
finished && [[ -n "$B" && "$(cat $U/status.json)" == *'"from_api_version":"1.6.81","from_ui_version":"1.6.90"'*"\"backup_path\":\"$B\""* ]]; check "status.json keeps the versions before and the backup" $?
fresh; cut_off rm "$FLAG" bash "$PKG/upgrade.sh"; run bash /root/pkg-floor/upgrade.sh
[[ $RC == 0 && "$OUT" == *"interrupted upgrade is now complete"* && "$(served_api)" == *1.6.83* && "$(marker)" == "api=1.6.83 ui=1.6.91 " && "$(phase)" == done ]] && grep -q 'Version=1.6.82' $U/previous/clustereye-api && clean; check "another version asked for: finished first, then upgraded from there" $?
fresh; cut_off rm "$FLAG" bash "$PKG/upgrade.sh"; CE_FREE_BYTES=1 run bash /root/pkg-floor/upgrade.sh
[[ $RC == 1 && "$(phase)" == failed && "$(phase_message)" == "The interrupted upgrade was completed, nothing else was changed"* ]] && new_served && clean; check "and when that is refused, says what was done" $?
fresh; cut_off rm "$FLAG" bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --api-version=1.6.82'
[[ $RC == 137 ]]; check "cut off in curl mode" $?
sed -i 's/1.6.90/1.6.89/' $WEB/version.json; piped --api-version=1.6.82; finished && [[ "$(served_api)" == *1.6.82* ]]; check "a component that was not upgraded is not compared" $?
fresh; api_behaviour slow_schema 1.6.82; echo 8 > "$T/slow-schema-seconds"; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh"
systemctl restart nginx; systemctl start clustereye-api; sleep 1; CE_VERIFY_LIMIT=4 upgrade; finished && new_served; check "schema change still running after a reboot: waited for" $?
fresh; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh"; upgrade
[[ $RC == 0 && "$OUT" == *"version is back:"* ]] && new_served && clean; check "API not started yet: restored first" $?
fresh; cut_off mv '*config.js.tmp*' bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --ui-version=1.6.91'
[[ $RC == 137 ]] && ! grep -q 1.6.91 $WEB/config.js && piped --ui-version=1.6.91; [[ $RC == 0 && "$OUT" == *"version is back:"* ]] && grep -q 1.6.91 $WEB/config.js; check "UI only, config.js not rendered yet: restored first" $?
fresh; cut_off rm "$FLAG" bash "$PKG/upgrade.sh"; echo "# mine" >> $CONF; cp $CONF "$T/edited"; api_behaviour crash 1.6.82; systemctl restart clustereye-api; upgrade
K=$(compgen -G "$CONF.kept.*"); [[ $RC == 3 && -f "$K" && "$OUT" == *"$K"* && "$(stat -c '%U %a' "$K")" == "root 600" ]] && cmp -s "$K" "$T/edited" && same; check "restored over an edited clustereye.conf: a copy is kept, for root only" $?
fresh; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh"; upgrade; [[ $RC == 0 && -z "$(compgen -G "$CONF.kept.*")" ]]; check "no copy of the one this upgrade wrote" $?

# ── Curl mode ──
fresh; piped --api-version=1.6.82
[[ $RC == 0 && "$(served_api)" == *1.6.82* && "$(served_ui)" == *1.6.90* && ! -e $U/backups && "$(phase)" == done ]]; check "curl mode, API only: UI untouched, no backup" $?
[[ "$(/usr/bin/curl -sk https://127.0.0.1/nginx-config-id)" =~ ^[0-9a-f]{32}$ ]]; check "nginx tells which configuration it has loaded" $?
fresh; piped --ui-version=1.6.91
[[ $RC == 0 && "$(served_api)" == *1.6.81* && "$(served_ui)" == *1.6.91* && "$(phase)" == done ]] && ! stopped; check "curl mode, UI only: API untouched" $?
fresh; api_behaviour crash 1.6.82; piped --api-version=1.6.82; restored; check "curl mode, crash: exit 3, restored" $?
fresh; api_behaviour down 1.6.81; systemctl stop clustereye-api; : > "$T/systemctl.log"; piped --ui-version=1.6.91
[[ $RC == 1 && "$OUT" == *"API"* && "$(served_ui)" == *1.6.90* ]] && same; check "UI only while the API is down: refused, as it could not be verified" $?
fresh; fake_ui 1.6.99 "$T/ui.tgz"; U91="$SITE/downloads/ui/v1.6.91"; cp "$U91/clustereye.tar.gz" "$T/ui.keep"; cp "$T/ui.tgz" "$U91/clustereye.tar.gz"; (cd "$U91" && sha256sum clustereye.tar.gz > clustereye.tar.gz.sha256)
piped --ui-version=1.6.91; refused && [[ "$OUT" == *1.6.91* ]]; check "UI that is another version than its name: refused before the switch" $?
cp "$T/ui.keep" "$U91/clustereye.tar.gz"; (cd "$U91" && sha256sum clustereye.tar.gz > clustereye.tar.gz.sha256)
mkdir -p "$SITE/downloads/api/v1.6.8"; cp "$SITE"/downloads/api/v1.6.82/* "$SITE/downloads/api/v1.6.8/"
fresh; piped --api-version=1.6.8; refused && [[ "$OUT" == *"1.6.8"* ]]; check "API 1.6.82 under the name 1.6.8: refused before the switch" $?
fresh; mkdir -p $U; : > $U/in-progress; piped; [[ $RC == 2 && "$OUT" == *"did not finish"* && -e $U/in-progress ]] && ! stopped; check "bare run: mentions an unfinished upgrade" $?
rm -rf /tmp/tmp.*   # of the runs that were killed
install -d /root/trap/lib; echo 'touch /run/ce-test/trapped' > /root/trap/lib/common.sh; cp "$PKG/manifest.json" /root/trap/
cd /root/trap || exit 1; fresh; piped --api-version=1.6.82; cd / || exit 1
[[ $RC == 0 && ! -e $T/trapped ]]; check "curl mode takes nothing from the current directory" $?
[[ -z "$(ls -d /tmp/tmp.* 2>/dev/null | while read -r d; do [[ -e $d/templates/nginx.conf ]] && echo "$d"; done)" ]]; check "and removes its downloads" $?
finish
