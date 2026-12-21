#!/usr/bin/env bash
# deploy/standalone/UPGRADE.md, followed literally: its commands are taken from
# the document and run, and what it names is compared with the code.
#   ```bash   blocks are commands; each has to be used by a test here
#   "..."     in the text is a message of the scripts, and has to exist there
source /repo/scripts/test-upgrade/helpers.sh
start_database
DOC="$SRC/UPGRADE.md"
U=/var/lib/clustereye-upgrade
CONF=/etc/nginx/conf.d/clustereye.conf
export CE_VERIFY_SETTLE=1

# ── Reading the document ────────────────────────────────────
mkdir -p "$T/blocks"; rm -f /run/ce-test/blocks/*
awk -v d="$T/blocks" '
  /^ *```bash$/ { n++; f = sprintf("%s/%02d", d, n); match($0, /^ */); ind = RLENGTH; next }
  /^ *```$/ { f = ""; next }
  f { print substr($0, ind + 1) > f }' "$DOC"
sed '/^ *```/,/^ *```$/d' "$DOC" > "$T/text"
: > "$T/used"
cmd() { # <regex>: prints the one block that contains it
  local f; f=$(grep -lE -- "$1" "$T"/blocks/*)
  [[ -n "$f" && "$f" != *$'\n'* ]] || { echo "UPGRADE.md: not exactly one block with: $1" >&2; echo "exit 98"; return; }
  echo "$f" >> "$T/used"; cat "$f"
}
in_doc() { grep -qF -- "$1" "$DOC"; }

# ── An administrator with sudo ──────────────────────────────
# sudo gives root the variables and fakes that only these tests need.
useradd -m admin
printf 'Defaults:admin env_keep += "CE_*"\nDefaults:admin secure_path="%s"\nadmin ALL=(ALL) NOPASSWD: ALL\n' "$PATH" > /etc/sudoers.d/ce-test
chmod 0440 /etc/sudoers.d/ce-test
as_admin() { run runuser -u admin -- env HOME=/home/admin bash -c "cd /home/admin || exit 97; $1"; } # <commands>
as_root()  { run env -C /root bash -c "$(sed 's/\bsudo -u postgres /runuser -u postgres -- /; s/\bsudo //g' <<< "$1")"; }
fresh() { install_old 1.6.81 1.6.90; rm -rf /root/ce-upgrade-*; install -m 0666 /dev/null "$T/curl.log"; }
new_served() { [[ "$(served_api)" == *'"1.6.82"'* && "$(served_ui)" == *'"1.6.91"'* ]]; }
old_served() { [[ "$(served_api)" == *'"1.6.81"'* && "$(served_ui)" == *'"1.6.90"'* ]]; }

make_package /root/pkg 1.6.82 1.6.91   # also published on the local site
start_site; publish 1.6.82 1.6.91
PKG=clustereye-api1.6.82-ui1.6.91.ceupdate
UNPACK=$(cmd 'sudo mkdir'); UPGRADE=$(cmd 'ce-upgrade-1.6.82/upgrade.sh$')

# ── The steps, as a user with sudo ──────────────────────────
fresh; echo "other" > /etc/clustereye/tls/mine.key
OUT="$(export PGHOST=/tmp PGPORT=5433; bash -c "$(cmd pg_size_pretty | sed 's/sudo -u postgres/runuser -u postgres --/')" 2>/dev/null)"
[[ "$OUT" =~ ^[0-9]+\ [kMG]B$ ]]; check "before: the size of the database" $?
in_doc "<https://archive.clustereye.com/updates/>" && grep -q "fetch('latest.json'" "$REPO/updates/index.html"; check "step 1: the page is there and reads latest.json" $?
in_doc "<https://archive.clustereye.com/updates/latest.json>"; check "and the document names latest.json" $?
as_admin "curl -fsS https://archive.clustereye.com/updates/latest.json"
URL=$(sed -n 's/^ *"url": "\(.*\)",$/\1/p' <<< "$OUT"); SUM=$(sed -n 's/^ *"sha256": "\(.*\)",$/\1/p' <<< "$OUT")
[[ "$URL" == *"/$PKG" && -n "$SUM" ]] && grep -q '"package"' <<< "$OUT"; check "step 1: latest.json has package, url and sha256" $?
as_admin "curl -fsSO $URL; $(cmd sha256sum)"; [[ "$OUT" == "$SUM  $PKG" ]]; check "step 2: the checksum" $?
as_admin "$UNPACK"; [[ $RC == 0 && -z "$(grep -v 'unable to resolve host' <<< "$OUT")" && "$(stat -c '%U %a' /root/ce-upgrade-1.6.82)" == "root 700" ]]; check "step 4: unpacked as root" $?
as_admin "$UPGRADE"$'\n'"$(cmd '^echo')"
[[ $RC == 0 && "$(tail -n 1 <<< "$OUT")" == 0 && "$OUT" == *"Upgrade complete"* && "$OUT" != *"[ERR]"* ]] && new_served; check "steps 5 and 6: upgraded, exit code 0" $?
F=$(compgen -G "$U/backups/*.dump"); BIN=$(sed -n 's/.*BIN=//p' <<< "$OUT")
[[ -s "$F" && "$OUT" == *"$F"* && -x "$BIN/pg_restore" ]]; check "the output names the backup and BIN" $?
as_admin "$(cmd status.json)"; [[ "$OUT" == *'"phase":"done"'* ]]; check "status.json, readable without sudo" $?
for f in "$CONF.bak.*" "/etc/clustereye/tls.old-*" /etc/clustereye/tls-MOVED.txt /etc/nginx/clustereye/tls/server.crt /etc/nginx/clustereye/tls/server.key; do
  compgen -G "$f" >/dev/null && in_doc "${f%\*}"; check "there as documented: $f" $?
done
as_admin "$UPGRADE"; [[ $RC == 1 && "$OUT" == *"already installed"* ]]; check "exit code 1" $?
as_admin "$UNPACK"; [[ $RC != 0 && "$OUT" == *"File exists"* ]]; check "an existing folder: refused, nothing is unpacked into it" $?

# The certificate, renewed as documented. nginx must serve the new one.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=renewed -keyout /home/admin/new.key -out /home/admin/new.crt 2>/dev/null
as_admin "$(cmd '<new-certificate>' | sed 's/<new-certificate>/new.crt/; s/<new-key>/new.key/')"; sleep 1
run bash -c 'openssl s_client -connect 127.0.0.1:443 </dev/null 2>/dev/null | openssl x509 -noout -subject'
cmp -s /root/tls-2026-12-19/server.key "$T/tls.key"; check "the old key was copied before" $?
[[ "$OUT" == *renewed* && "$(stat -c '%U %a' /etc/nginx/clustereye/tls/server.key)" == "root 600" ]]; check "certificate renewed as documented" $?
as_admin "$(cmd 'rm -r')"; [[ $RC == 0 && ! -e /root/ce-upgrade-1.6.82 ]]; check "step 7: folder deleted" $?

# ── As root, without sudo ───────────────────────────────────
fresh; cp "$SITE/updates/$PKG" /root/; hide_cmd sudo
as_root "$UNPACK"; [[ $RC == 0 ]]; check "as root: unpacked" $?
as_root "$(cmd ' --no-backup')"; [[ $RC == 0 && -z "$(ls $U/backups 2>/dev/null)" ]] && new_served; check "as root, --no-backup: upgraded without a backup" $?
unhide_cmd sudo

# Without gpg.
fresh; as_admin "$UNPACK"; hide_cmd gpg; as_admin "$UPGRADE"; unhide_cmd gpg
[[ $RC == 0 && "$OUT" == *"the ClusterEye signature was NOT checked"* ]]; check "without gpg: a warning, then upgraded" $?

# ── Exit codes 3 and 4 ──────────────────────────────────────
fresh; as_admin "$UNPACK"; api_behaviour crash 1.6.82; as_admin "$UPGRADE"
[[ $RC == 3 && "$OUT" == *"The upgrade did not succeed"* ]] && old_served; check "exit code 3: the previous version runs" $?
fresh; as_admin "$UNPACK"; api_behaviour crash 1.6.82
(until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & watcher=$!
as_admin "$UPGRADE"; wait $watcher
[[ $RC == 4 && "$OUT" == *"The files of the previous version are all in place"* ]]; check "exit code 4: names the way out" $?
[[ "$OUT" == *"rm $U/in-progress"* && "$OUT" == *"sudo /root/ce-upgrade-1.6.82/upgrade.sh --recover"* && "$OUT" == *"Restore the database by hand"* ]]; check "and the file, the command and the section of the document" $?
grep -qx '## Restore the database by hand' "$DOC"; check "which exists under that name" $?
LOOK=$(cmd 'systemctl status clustereye-api nginx'); for c in "systemctl status clustereye-api nginx" "journalctl -u clustereye-api -n 100" "nginx -t"; do
  [[ "$OUT" == *"$c"* && "$LOOK" == *"sudo $c"* ]]; check "both say: $c" $?
done
RECOVER=$(cmd 'ce-upgrade-1.6.82/upgrade.sh --recover$')
as_admin "$RECOVER"; [[ $RC == 4 ]]; check "--recover while the old version cannot start: 4 again" $?

# ── Restoring the database ──────────────────────────────────
db() { (cd / && runuser -u postgres -- psql -v ON_ERROR_STOP=1 -XAtqh /tmp -p 5433 -d "${2:-clustereye}" -c "$1"); }
NAMES=$(cmd '^F='); EXPORT=$(cmd '^export PGHOST'); LIST=$(cmd '^ls -l')
BEFORE=$(cmd Dumped; cmd 'systemctl stop'; cmd createdb)
LOAD=$(cmd exit-on-error); NEWER=$(cmd transaction_timeout)
EXCHANGE=$(cmd 'TO clustereye_damaged;'); WHO=$(cmd pg_stat_activity); START=$(cmd 'systemctl start')
OLDER=$(cmd 'clustereye_damaged_old')
BACK=$(cmd "clustereye_damaged RENAME TO clustereye'"); DROP=$(cmd clustereye_damaged$); UNDO=$(cmd if-exists)
restore() { # <commands> [commands to run first]: each has to succeed
  run bash -ec "export PGHOST=/tmp PGPORT=5433 HOME=/root
$(sed "s/<backup-file>/${F##*/}/; s#^BIN=.*#BIN=$BIN#" <<< "$NAMES")
${2:-}
$1"
}
rows() { echo "$(db 'SELECT count(*) FROM users')"; }
# The tables have to belong to the API's user, and it has to be able to write.
usable() {
  [[ "$(db "SELECT string_agg(DISTINCT tableowner, ',') FROM pg_tables WHERE schemaname = 'public'")" == clustereye \
     && "$(db "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'clustereye'")" == clustereye ]] \
    && psql -XqAt -h 127.0.0.1 -p 5433 -U clustereye -d clustereye -v ON_ERROR_STOP=1 -c 'BEGIN; INSERT INTO users VALUES (2); ROLLBACK' >/dev/null
}
damage() { db 'TRUNCATE users'; }
db 'ALTER TABLE users OWNER TO clustereye'
in_place() { [[ $RC == 0 && "$(rows) $(db 'SELECT count(*) FROM users' clustereye_damaged)" == "1 0" ]] && usable; }

# After exit code 4: in-progress exists. --recover starts the API, not the admin.
# The backup was made before the owner was set above, so make one that has it.
run lib backup::run; F=$(sed -n 's/.*Database backup: \(.*\) (.*/\1/p' <<< "$OUT"); [[ -s "$F" ]] || exit 99
run bash -c "$LIST"; [[ "$OUT" == *"${F##*/}"* ]]; check "the backups are listed" $?
NAME=$(grep -oE 'clustereye-[0-9]{8}T[0-9]{6}Z-api[0-9.]+\.dump' "$DOC"); [[ "$(tr 0-9 9 <<< "$NAME" | tr -s 9)" == "$(tr 0-9 9 <<< "${F##*/}" | tr -s 9)" ]]; check "and named like the example" $?
damage; restore "$BEFORE"$'\n'"$LOAD"$'\n'"$EXCHANGE"; in_place && [[ -e $U/in-progress ]]; check "restored after exit code 4" $?
api_behaviour ok 1.6.81; as_admin "$RECOVER"; [[ $RC == 3 && ! -e $U/in-progress && "$(rows)" == 1 ]] && old_served; check "then --recover: the previous version runs, no upgrade" $?
restore "$DROP"

for c in "$LOAD" "$NEWER"; do
  damage; restore "$BEFORE"$'\n'"$c"$'\n'"$EXCHANGE"$'\n'"$START"
  in_place && wait_http http://127.0.0.1:8080/health; check "whole database restored, the damaged one kept: ${c:0:60}" $?
  [[ "$OUT" == *"Dumped from database version"*"Dumped by pg_dump version"* ]]; check "both versions shown" $?
  restore "$DROP"; [[ $RC == 0 ]] && ! db 'SELECT 1' clustereye_damaged 2>/dev/null; check "the damaged one deleted" $?
  damage
  restore "$(sed 's/-u postgres /-u nobody /g' <<< "$BEFORE"$'\n'"$c"$'\n'"$EXCHANGE"$'\n'"$START")" "$(sed 's/<server>/127.0.0.1/; s/5432/5433/; s/<administrator>/clustereye/' <<< "$EXPORT")"
  in_place; check "the same for a database on another server" $?
  restore "$DROP"
done

# An open session on the new database: the exchange does both or nothing.
damage; restore "$BEFORE"$'\n'"$LOAD"
(cd / && exec runuser -u postgres -- psql -Xqh /tmp -p 5433 -d clustereye_restore -c 'SELECT pg_sleep(60)') >/dev/null 2>&1 & sleep 1
restore "$EXCHANGE"; [[ $RC != 0 && "$(rows)" == 0 ]] && db 'SELECT 1' clustereye_restore >/dev/null; check "a session is open: the exchange fails and changes nothing" $?
restore "$WHO"; [[ $RC == 0 && "$OUT" == *clustereye_restore*postgres*psql* ]]; check "the query shows it" $?
db "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'clustereye_restore'" >/dev/null; wait $!
restore "$EXCHANGE"; in_place; check "repeated without it: done" $?
restore "$BACK"; [[ $RC == 0 && "$(rows)" == 0 && "$(db 'SELECT count(*) FROM users' clustereye_restore)" == 1 ]]; check "exchanged back" $?
restore "$UNDO"$'\n'"$BEFORE"$'\n'"$LOAD"$'\n'"$EXCHANGE"; in_place; check "and a second try works" $?
restore "$BEFORE"$'\n'"$LOAD"; restore "$EXCHANGE"; [[ $RC != 0 && "$OUT" == *clustereye_damaged*"already exists"* ]]; check "a damaged one of an earlier restore is in the way" $?
damage; restore "$OLDER"$'\n'"$EXCHANGE"; in_place && db 'SELECT 1' clustereye_damaged_old >/dev/null; check "renamed as documented: done" $?
restore "$DROP"

restore "$(cmd createdb)"; restore "${LOAD%<*}< /dev/null"; [[ $RC != 0 ]]; check "an unreadable backup is an error" $?
restore "$UNDO"; [[ $RC == 0 && "$(rows)" == 1 ]] && ! db 'SELECT 1' clustereye_restore 2>/dev/null; check "the incomplete database removed, ClusterEye's unchanged" $?
sed -n '/^# Restore/,/^$/s/^#   //p' "$SRC/lib/backup.sh" | sort > "$T/in-code"
printf '%s\n' "$EXPORT" "$BEFORE" "$LOAD" "$NEWER" "$EXCHANGE" "$START" 'cd /' | grep -v Dumped | sort > "$T/in-doc"
run diff "$T/in-code" "$T/in-doc"; check "the same commands as in lib/backup.sh" $RC

# The other way out of exit code 4, at last.
fresh; as_admin "$UNPACK"; api_behaviour crash 1.6.82; after=$T/systemctl.log
(until grep -q '^start clustereye-api' "$after"; do sleep 0.1; done; api_behaviour crash 1.6.81) & watcher=$!
as_admin "$UPGRADE"; wait $watcher; [[ $RC == 4 ]]; check "exit code 4 again" $?
api_behaviour ok 1.6.82; as_admin "$(cmd in-progress)"; as_admin "$UPGRADE"; [[ $RC == 0 ]] && new_served; check "in-progress removed: an upgrade goes through" $?

# ── After an upgrade from the UI ────────────────────────────
# Started as the helper does it: the scripts are gone when it has ended.
UI_RECOVER=$(cmd 'package/upgrade.sh --recover$'); UI_LOOK=$(cmd 'journalctl -u clustereye-upgrade ')
from_ui() {
  mkdir -p -m 0700 $U/run; cp -R /root/pkg $U/run/id
  run env -C / CE_UNATTENDED=1 CE_RUN_ID=0123456789abcdef0123456789abcdef bash $U/run/id/upgrade.sh --no-backup; rm -r $U/run
}
fresh; api_behaviour crash 1.6.82
(until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & watcher=$!
from_ui; wait $watcher; [[ $RC == 4 && "$OUT" == *"$UI_RECOVER"* ]]; check "from the UI, exit code 4: the log names the documented command" $?
api_behaviour ok 1.6.81; as_admin "$UI_RECOVER"; [[ $RC == 3 ]] && old_served; check "which puts the previous version back" $?
[[ ! -e $U/package/upgrade.sh ]]; check "and then no upgrade is left to undo" $?
[[ -e "$SRC/templates/clustereye-upgrade.service" && "$UI_LOOK" == *"systemctl status clustereye-api"* ]]; check "the log is that of the helper's unit" $?
api_behaviour ok 1.6.82; from_ui; [[ $RC == 0 && ! -e $U/package ]] && new_served; check "from the UI: upgraded" $?

# ── With internet ───────────────────────────────────────────
fresh; as_admin "$(cmd 'bash -s --$')"; [[ $RC == 2 && "$OUT" == *1.6.82*1.6.91*1.6.81*1.6.90* ]] && old_served; check "exit code 2: versions shown, nothing changed" $?
as_admin "$(cmd 'bash -s -- --yes')"; [[ $RC == 0 && ! -e $U/backups ]] && new_served; check "--yes: upgraded without a backup" $?
: > "$T/systemctl.log"; as_admin "$(cmd 'bash -s -- --yes')"; [[ $RC == 0 ]] && grep -q '^stop clustereye-api' "$T/systemctl.log" && new_served; check "--yes again: everything is installed again, with an outage" $?
fresh; as_admin "$(cmd 'bash -s -- --api')"; [[ $RC == 0 ]] && new_served; check "chosen versions" $?

# ── The text against the code ───────────────────────────────
run diff <(ls "$T"/blocks/*) <(sort -u "$T/used"); check "every command block is used by a test" $RC
grep -vhE '^[[:space:]]*#' "$SRC/upgrade.sh" "$SRC"/lib/*.sh > "$T/code"

bad=""; n=0
while IFS= read -r m; do n=$((n + 1)); grep -qF -- "$m" "$T/code" || bad+="$m"$'\n'
done < <(sed 's/`[^`]*`//g' "$T/text" | tr -s '\n ' ' ' | grep -oE '"[^"]+"' | tr -d '"')
OUT="$n messages, not in the code: $bad"; [[ -z "$bad" && $n -gt 15 ]]; check "every quoted message exists" $?

codes_doc=$(sed -n 's/^| \([0-9]*\) |.*/\1/p' "$T/text" | sort -u | xargs)
codes_code=$({ grep -oE '\b(exit|rc=)[ ]?[0-9]+' "$SRC/upgrade.sh" | grep -oE '[0-9]+$'
               sed -n '/^download::plan_upgrade()/,/^}/p' "$SRC/lib/download.sh" | grep -oE 'return [0-9]+' | grep -oE '[0-9]+$'; } | awk '$1 <= 128' | sort -u | xargs)
codes_help=$(bash "$SRC/upgrade.sh" --help | sed -n '/^Exit codes/,$p' | grep -oE '\b[0-9]\b' | sort -u | xargs)
OUT="document: $codes_doc, code: $codes_code, help: $codes_help"
[[ "$codes_doc" == "0 1 2 3 4" && "$codes_code" == "$codes_doc" && "$codes_help" == "$codes_doc" ]]; check "the same exit codes in document, code and --help" $?

opts_doc=$(grep -oE -- '--(yes|no-backup|recover|api-version|ui-version)\b' "$DOC" | sort -u | xargs)
opts_code=$(sed -n '/^upgrade::parse_args/,/^}/p' "$SRC/upgrade.sh" | grep -oE -- '^ +[^ ].*\) ' | grep -oE -- '--[a-z-]+' | grep -v help | sort -u | xargs)
OUT="document: $opts_doc, code: $opts_code"; [[ -n "$opts_doc" && "$opts_doc" == "$opts_code" ]]; check "every option is documented" $?

# The paths: those of the code, with the endings that the code adds.
lib eval 'printf "%s\n" "$TLS_OLD_DIR" "$TLS_OLD_NOTE" "$TLS_OLD_DIR.old-<time>" "$TLS_DIR" "$CE_UPGRADE_DIR" "$TLS_CERT" "$TLS_KEY" "$TLS_PASS" "$TLS_DIR.discard-<time>" \
  "$NGINX_CONF.bak.<number>" "$NGINX_CONF.broken.<number>" "$NGINX_CONF.kept.<time>" "$CE_UPGRADE_DIR/nginx-includes-<time>" \
  "$BACKUP_DIR" "$CE_UPGRADE_DIR/logs" "$CE_UPGRADE_DIR/package" "$CE_UPGRADE_DIR/package/upgrade.sh" "$ROLLBACK_DIR" "$ROLLBACK_FLAG" "$CE_UPGRADE_DIR/status.json" "$SECRETS_FILE"' | sort > "$T/paths-code"
grep -oE '/(etc|var)/[A-Za-z0-9_./<>-]+' "$DOC" | sed 's#/<backup-file>$##; s#[.]$##' | grep -vx /etc/clustereye | sort -u > "$T/paths-doc"
run diff "$T/paths-code" "$T/paths-doc"; check "the same paths in document and code" $RC
for c in '${NGINX_CONF}.bak.$(date' '${NGINX_CONF}.broken.$(date' '${NGINX_CONF}.kept.$(date' '${CE_UPGRADE_DIR}/nginx-includes-$(date' '${TLS_OLD_DIR}.old-$(date' 'discard="${TLS_DIR}.discard"' '${discard}-$(date'; do
  OUT=""; grep -qF -- "$c" "$T/code"; check "the code still has $c" $?
done
# Facts in the text: the numbers come from the code.
flat=$(tr -s '\n ' ' ' < "$T/text")
says() { OUT="not in UPGRADE.md: $1"; [[ "$flat" == *"$1"* ]]; check "the document says: $1" $?; }
words=(zero one two three four five)
says "the newest ${words[$(sed -nE 's/^readonly BACKUP_KEEP=([0-9]+).*/\1/p' "$T/code")]} and, in addition, the first one of a series of attempts"
says "no new backup for $(($(sed -nE 's/^readonly ROLLBACK_SERIES=([0-9]+).*/\1/p' "$T/code") / 3600)) hours"
says "at least $(($(sed -nE 's/^readonly BACKUP_RESERVE=\$\(\(([0-9 *]+)\)\).*/\1/p' "$T/code") / 1073741824)) GB must stay free"
says "up to $(($(sed -nE 's/.*CE_VERIFY_SCHEMA_LIMIT ([0-9]+)\).*/\1/p' "$T/code") / 60)) minutes"
# 1 GiB for the backup's reserve, and almost 1 GB for the program files.
says "at least the size of the database plus 2 GB"
says "Take the one from before the first attempt that failed**; later ones can contain the damage. Only if ClusterEye then ran for days without missing data, take the newest one from before the next attempt."
OUT=""; grep -q 'take the one from before the first attempt that failed\.' "$T/code" && grep -q 'Only if ClusterEye then ran for days without missing data' "$T/code" && grep -q 'take the newest one from before the next attempt' "$T/code"; check "and so does the script" $?
says "If you try again after more than $(($(sed -nE 's/^readonly ROLLBACK_SERIES=([0-9]+).*/\1/p' "$T/code") / 3600)) hours, the script no longer protects the backup from before your first attempt.** Copy that backup to another place before you try again."
slow=$(($(sed -nE 's/.*CE_VERIFY_SLOW_LIMIT ([0-9]+)\).*/\1/p' "$T/code") / 60))
says "with a large database up to $slow minutes"
says "\"the API runs but does not answer\", the script waited $slow minutes."
says "It keeps ports, listen addresses, certificate paths and the server names of ClusterEye's own site. It warns about each other server name and port in that file."
says "\`--yes\`, or the same versions again, installs everything again even if it is up to date, with a short outage"
# --recover: 0, 3 and 4 as tests/recover.sh proves them.
says "Exit code 3 now means success: the previous version runs again. 0 is success as well: the new version works after all. With 4 neither runs."
# tests/helper.sh proves these.
says "when the server starts again, it finishes the interrupted upgrade if the new version works; if not, it puts the previous version back."
says "An upgrade with internet is not repaired by itself, nor is the first upgrade that brings this function: then run the command again."
says "After an upgrade with a package, the server also tries this by itself whenever it starts."
says "Exit code 0 then means that the upgrade was finished or that there was nothing to do, 3 that the previous version runs again."
says "It puts the previous version back and starts it; code 3 means success."
says "After a lost SSH session, \`message\` has the reason and \`exit_code\` the code. After code 4, running it with \`--recover\` also prints the advice again."
says "exists, run \`upgrade.sh --recover\`"
says "**Step 5 or 6 failed:** ClusterEye's database is unchanged. Remove the incomplete one, then begin again at step 5 or go to step 8."
says "stop the API as in step 4, then exchange the databases back"
says "begin again at step 5 with another backup. To use ClusterEye as it was, go to step 8."
says "Exit code 3 means success here: the previous version runs again. 0 is success as well"
says "After a power failure or a killed upgrade, the server finishes it or puts the previous version back by itself."
says "You need it in step 6"; says "both main versions in step 3"; says "repeat step 7"; says "everything is as before step 7"
n=0; for h in "Choose the backup" "Name the backup" "Compare the versions" "Stop the API" "Create a new database" "Load the backup" "Exchange the databases" "Start ClusterEye" "Delete the damaged database"; do
  n=$((n + 1)); OUT=""; grep -q "^\*\*$n\. $h" "$DOC"; check "restore step $n: $h" $?
done
says "Do not run the same upgrade again**"
says "Do not start it before step 7 has succeeded"
row() { # <code> <phrase in "The server now"> <phrase in "What to do">
  local l; l=$(grep "^| $1 |" "$T/text"); IFS='|' read -r _ _ _ now todo _ <<< "$l"; OUT="$l"
  [[ "$now" == *"$2"* && "$todo" == *"$3"* ]]; check "exit code $1: $2" $?
}
row 0 "Runs the new version" "Nothing"; row 1 "Unchanged" "last messages"; row 2 "Unchanged" "--yes"
row 3 "Runs the previous version again" "did not succeed"; row 4 "may be down" "next section"
for m in "The versions in this package are already installed" "The package is older than this server" "Another upgrade is running" \
         "File is not part of this package" "Other users could replace this package" "The package is damaged or was changed" \
         "pg_dump was not found on this server" "is older than the database server" "Not enough free space on" "The database on" \
         "nginx is not running" "nginx does not accept its present configuration" "does not belong to root alone" "is, or contains, a mount point" \
         "Going back automatically was tested only from"; do
  OUT=""; grep -qE "^\| \"$m\".* \| .{15}" "$T/text"; check "a row for: $m" $?
done
for a in $(grep -oE '\]\(#[a-z-]+\)' "$DOC" | tr -d '](#)'); do
  grep -E '^#+ ' "$DOC" | tr 'A-Z ' 'a-z-' | grep -qE "^#+-$a\$"; check "link to #$a" $?
done

run lib verify::print_summary
[[ "$OUT" == *"https://archive.clustereye.com/deploy/standalone/UPGRADE.md"* && "$OUT" == *"$(cmd 'bash -s -- --yes')"* && "$OUT" == *"sudo /root/ce-upgrade-X.Y.Z/upgrade.sh"* ]]; check "the installer's summary says the same" $?
run curl -fsS https://archive.clustereye.com/deploy/standalone/UPGRADE.md; [[ $RC == 0 && "$OUT" == "$(cat "$DOC")" ]]; check "and its link is where the document is published" $?
finish
