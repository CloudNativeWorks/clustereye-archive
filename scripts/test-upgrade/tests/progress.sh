#!/usr/bin/env bash
# progress::set — status.json
source /repo/scripts/test-upgrade/helpers.sh
F=/var/lib/clustereye-upgrade/status.json
field() { PYTHONUTF8=1 python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$F" "$1"; }

run lib progress::set verify
[[ $RC == 0 && -z "$OUT" && "$(stat -c '%U %a' "$F")" == "root 644" ]]; check "status.json written, readable by the API" $?
run python3 -c 'import json; print(",".join(json.load(open("'"$F"'"))))'
[[ "$OUT" == format,phase,exit_code,message,api_version,ui_version,from_api_version,from_ui_version,started_at,updated_at,backup_path,run_id ]]
check "exactly the agreed fields" $?
msg=$'quote " back\\slash\ttab\nline \e[31m ğ'
steps() {
  CE_API_VERSION=1.6.82 CE_UI_VERSION=1.6.91 CE_FROM_API_VERSION=1.6.81 CE_FROM_UI_VERSION=1.6.90
  CE_BACKUP_PATH=/var/lib/clustereye-upgrade/backups/x.dump
  progress::set backup; sleep 1.1; progress::set failed "$1"
}
run lib eval "$(declare -f steps); steps $(printf %q "$msg")"
[[ $RC == 0 && "$(field phase)" == failed && "$(field message)" == 'quote " back\slash tab line  [31m ğ' ]]; check "message escaped into valid JSON" $?
[[ "$(field api_version) $(field ui_version) $(field from_api_version) $(field from_ui_version) $(field backup_path)" \
  == "1.6.82 1.6.91 1.6.81 1.6.90 /var/lib/clustereye-upgrade/backups/x.dump" ]]; check "versions and backup path" $?
[[ "$(field started_at)" < "$(field updated_at)" && "$(field started_at)" =~ ^[0-9]{4}-[0-9-]+T[0-9:]+Z$ ]]; check "started_at kept, updated_at moves on" $?
[[ "$(ls -A /var/lib/clustereye-upgrade)" == *status.json* ]] && ! compgen -G '/var/lib/clustereye-upgrade/*.tmp*' >/dev/null; check "no temporary file left" $?
for loc in C C.UTF-8; do
  LC_ALL=$loc lib progress::set check $'caf\xe9 "q" \xf0\x9f'
  run field message; [[ "$OUT" == 'caf? "q" ??' ]]; check "invalid UTF-8 replaced, JSON still valid ($loc)" $?
  LC_ALL=$loc lib progress::set check 'ğ € 😀'
  run field message; [[ "$OUT" == 'ğ € 😀' ]]; check "valid UTF-8 kept ($loc)" $?
done
for p in verify backup install schema check rolling_back done rolled_back failed; do
  lib progress::set "$p" && [[ "$(field phase)" == "$p" ]] || break
done
[[ "$(field phase)" == failed ]]; check "all nine phases accepted" $?
run lib progress::set nonsense; [[ $RC != 0 && "$(field phase)" == failed ]]; check "unknown phase refused" $?
rm "$F"; mkdir "$F"; touch "$F/x"
run lib eval 'progress::set check; echo still running'
[[ $RC == 0 && "$OUT" == *WARN*"still running" ]]; check "a status file that cannot be written does not stop the upgrade" $?
rm -rf /var/lib/clustereye-upgrade/status.json
# ── How a run ended ──
for p in verify backup install schema check rolling_back; do lib progress::set $p; [[ "$(field exit_code)" == None ]] || break; done
[[ "$(field exit_code)" == None && "$(field phase)" == rolling_back && "$(field format)" == 1 ]]; check "format 1; while it runs: exit_code null" $?
lib progress::set "done"; a=$(field exit_code); lib progress::set rolled_back; b=$(field exit_code); lib progress::set failed x 1; c=$(field exit_code); lib progress::set failed x 4; OUT="$a $b $c $(field exit_code)"
[[ "$OUT" == "0 3 1 4" ]]; check "done 0, rolled_back 3, failed 1 or 4" $?
lib progress::prepare_done; OUT=$(cat $F.done); [[ "$OUT" == '{"format":1,"phase":"done","exit_code":0,'* ]]; check "so says the copy for a full disk" $?; rm -f $F.done
# ── On disk, and what --recover may say ──
synced() { awk -v f="$1" '$1 == "sync" && index($0, f) { s = NR } $1 == "mv" && index($0, "status.json") { m = NR } END { exit !(s && m && s < m) }' "$T/fake.log"; }
for c in sync mv; do real=$(type -P $c); fake $c <<< "exec $real \"\$@\""; done
for p in "done" rolled_back failed; do
  fake_log > /dev/null; lib progress::set $p; OUT=$(cat "$T/fake.log"); synced status.json.tmp && [[ "$(tail -n 1 "$T/fake.log")" == "sync -- /var/lib/clustereye-upgrade" ]]; check "$p is on disk before and after it gets its name" $?
done
fake_log > /dev/null; lib progress::prepare_done; OUT=$(cat "$T/fake.log"); [[ "$OUT" == *"sync -- "*status.json.done.tmp* ]]; check "so is the copy for a full disk" $?
fake_log > /dev/null; lib progress::set backup; ! grep -q '^sync' "$T/fake.log"; check "a step in between is not flushed" $?
no_fakes
installed() { printf 'api=%s\nui=%s\n' "$1" "$2" > /var/lib/clustereye-upgrade/installed-versions; }
left() { rm -f $F $F.done; CE_API_VERSION=1.6.82 CE_UI_VERSION=1.6.91 CE_FROM_API_VERSION=1.6.81 lib progress::set "$1"; } # <phase>
for p in verify backup; do left $p; installed 1.6.81 1.6.90; lib progress::settle; [[ "$(field phase) $(field message)" == "failed The upgrade was cut off before anything was changed" && "$(field exit_code)" == 1 ]]; check "settle: $p, other versions installed" $?; done
for p in install schema check rolling_back; do
  left $p; installed 1.6.81 1.6.90; lib progress::settle; run field message
  [[ "$(field phase)" == failed && "$OUT" == *"not installed. Installed: api 1.6.81, ui 1.6.90"* && "$OUT" != *"before anything"* && "$(field exit_code)" == None ]]; check "settle: $p, other versions installed: says no more than that" $?
  left $p; installed 1.6.82 1.6.91; lib progress::settle; [[ "$(field phase) $(field exit_code)" == "done 0" ]]; check "settle: $p, its versions installed" $?
done
left check; mv $F $F.done; sed -i 's/"check"/"done"/' $F.done; : > $F; installed 1.6.82 1.6.91; lib progress::settle
[[ "$(field phase) $(field from_api_version)" == "done 1.6.81" && ! -e $F.done ]]; check "settle: an empty file, the versions are in the prepared copy" $?
: > $F; run lib progress::settle; [[ $RC == 0 && ! -e $F && "$OUT" == *"not known how the last upgrade ended"* ]]; check "settle: an empty file and nothing else: says that it does not know" $?
CE_RUN_ID=$(printf 'a%.0s' {1..32}) lib progress::set check; installed 1.6.81 1.6.90; lib progress::settle; [[ "$(field phase) $(field run_id)" == "failed $(printf 'a%.0s' {1..32})" ]]; check "settle: keeps the run's id" $?

# ── The file that nginx serves ──
P=/usr/share/clustereye/upgrade-status; ID=0123456789abcdef0123456789abcdef
rm -rf /usr/share/clustereye; mkdir -p /usr/share/clustereye
lib progress::set check; lib progress::prepare_done; [[ ! -e $P && "$(field run_id)" == "" ]]; check "no run id: no public file, run_id is empty" $?
export CE_RUN_ID=$ID
CE_API_VERSION=1.6.82 CE_BACKUP_PATH=/secret run lib progress::set rolling_back "The reason"
[[ $RC == 0 && -z "$OUT" && "$(field run_id)" == $ID && "$(ls -A $P)" == $ID.json && "$(stat -c '%U:%G %a' $P $P/$ID.json)" == $'root:root 755\nroot:root 644' ]]; check "with one: run_id, and one public file" $?
public() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(",".join(d), d["format"], d["phase"], d["exit_code"], d["updated_at"])' $P/$ID.json; }
run public; [[ "$OUT" == "format,phase,exit_code,updated_at 1 rolling_back None $(field updated_at)" ]]; check "exactly four fields" $?
lib progress::set failed x 4; run public; [[ "$OUT" == *" 1 failed 4 "* ]]; check "with the exit code at the end" $?
lib progress::prepare_done; [[ "$(ls -A $P)" == $ID.json ]] && public | grep -q failed; check "the prepared end is not public" $?
lib progress::done; run public; [[ "$OUT" == *" 1 done 0 "* && "$(field phase)" == "done" ]]; check "done" $?
for bad in ../../../../tmp/x "${ID}a" "${ID^^}" "$ID/x" ''; do CE_RUN_ID=$bad lib progress::set check; done
OUT=$(ls -A $P /tmp); [[ "$(ls -A $P)" == $ID.json && ! -e /tmp/x.json ]]; check "another form of id: no public file" $?
for a in 25 23; do touch -d "$a hours ago" $P/$(printf "%032d" $a).json; done; touch -d '2 days ago' $P/$ID.json.tmp; echo x > $F.done
run lib progress::begin; OUT+=$(ls -A $P); [[ $RC == 0 && "$(ls -A $P)" == "$(printf "%032d" 23).json"$'\n'$ID.json && ! -e $F && ! -e $F.done ]]; check "a run begins: status.json and public files older than a day are removed" $?
rm -rf $P; run lib progress::begin; [[ $RC == 0 && -z "$OUT" ]]; check "also without the folder" $?
unset CE_RUN_ID

# ── A full disk ──
D=/dev/shm/ce; rm -rf $D; mkdir $D   # a small file system of its own
put() { run lib progress::_put $D/s.json sync "$1"; }
put '{"phase":"verify","long":"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"}'; head -c 200M /dev/zero > $D/fill 2> /dev/null
! echo x > $D/new 2> /dev/null; full=$?; put '{"phase":"failed"}'
[[ $full == 0 && $RC == 0 && "$(python3 -c 'import json; print(json.load(open("/dev/shm/ce/s.json"))["phase"])')" == failed && ! -e $D/s.json.tmp ]]; check "no space for a new file: the old one is written over" $?
rm $D/s.json; head -c 200M /dev/zero > $D/fill2 2> /dev/null; put x; [[ $RC == 1 ]]; check "nothing there to write over: fails" $?
rm -rf /dev/shm/ce /var/lib/clustereye-upgrade
finish
