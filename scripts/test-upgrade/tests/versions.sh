#!/usr/bin/env bash
# Where the installed versions come from, and which of those are trusted.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
NEW=/var/lib/clustereye-upgrade/installed-versions
OLD=/etc/clustereye/installed-versions
BIN=/usr/local/bin/clustereye-api
WEB=/usr/share/clustereye/web
all() { for c in api ui; do echo "$c [$(download::installed_version $c)] [$(download::hinted_version $c)]"; done; }
versions() { run lib eval "$(declare -f all); all"; }
forge() { runuser -u clustereye -- bash -c "rm -f $OLD; $1"; } # <command that makes the old marker>

# ── Trusted sources ──
forge "printf 'api=1.0.0\nui=1.0.0\n' > $OLD"
versions; [[ "$OUT" == $'api [1.6.81] [1.0.0]\nui [1.6.90] [1.0.0]' ]]; check "binary stamp and config.js beat the old marker, which is only a hint" $?
install -d /var/lib/clustereye-upgrade; printf 'api=1.6.82\nui=1.6.91\n' > "$NEW"
versions; [[ "$OUT" == $'api [1.6.82] '*$'\nui [1.6.91] '* ]]; check "the new marker beats the stamp and config.js" $?
printf 'api=unknown\nui=unknown\n' > "$NEW"
versions; [[ "$OUT" == $'api [1.6.81] '*$'\nui [1.6.90] '* ]]; check "unknown in the new marker falls through to them" $?
rm "$NEW"
head -c 3000000 /dev/zero >> "$BIN"; for _ in 1 2 3; do echo "buildinfo.Version=9.9.9" >> "$BIN"; done
echo 'touch /run/ce-test/binary-was-run' >> "$BIN"
versions; [[ "$OUT" == $'api [1.6.81] '* && "$OUT" != *"Command failed"* && ! -e $T/binary-was-run ]]; check "first stamp of a large binary is read, without running it" $?
echo 'no stamp' > "$BIN"
versions; [[ "$OUT" == $'api [] [1.0.0]\n'* ]]; check "binary without a stamp: the old marker stays a hint" $?

# ── Old marker that cannot be used ──
echo 'api=9.9.9' > /root/target; chmod 0600 /root/target
forge "ln -s /root/target $OLD"
versions; [[ "$OUT" == $'api [] []\n'* ]]; check "old marker linked to a root-only file is not read" $?
forge "printf 'api=1.6.81\e[31m\n' > $OLD"
versions; [[ "$OUT" == $'api [] []\n'* ]]; check "malformed version counts as unknown" $?
forge "mkfifo $OLD"
run timeout 30 bash -c "$(declare -f lib); SRC=$SRC; lib download::hinted_version api"; [[ $RC == 0 && -z "$OUT" ]]; check "FIFO does not hang" $?

# ── An older package against a forged marker ──
make_package "$T/older" 1.6.80 1.6.89
install_old 1.6.81 1.6.90
n=0
for m in "printf 'api=1.0.0\nui=1.0.0\n' > $OLD" ": > $OLD" "printf 'api=1.0.0\n' > $OLD; chmod 000 $OLD" "ln -s /root/target $OLD" "true"; do
  forge "$m"; n=$((n + 1))
  run lib package::check_newer "$T/older"
  [[ $RC == 1 && "$OUT" == *1.6.81* ]]; check "older package refused with a stamped binary, forged marker $n" $?
done
echo 'no stamp' > "$BIN"; rm $WEB/config.js
forge "printf 'api=1.6.70\nui=1.6.70\n' > $OLD"
run lib package::check_newer "$T/older"
[[ $RC == 0 && "$OUT" == *"installed api version"* && "$OUT" == *"installed ui version"* ]]; check "only a hint: console run warns about both and continues" $?
OUT="$(CE_UNATTENDED=1 lib package::check_newer "$T/older" 2>&1)"; RC=$?
[[ $RC == 1 && "$OUT" == *"installed api version"* ]]; check "only a hint: CE_UNATTENDED=1 refuses" $?
forge "printf 'api=1.6.99\n' > $OLD"
run lib package::check_newer "$T/older"; [[ $RC == 1 && "$OUT" == *1.6.99* ]]; check "a hint newer than the package still refuses" $?

# ── Writing ──
before=$(cat "$OLD")
run lib download::write_installed_versions 1.6.82 1.6.91
[[ $RC == 0 && "$(cat "$NEW")" == $'api=1.6.82\nui=1.6.91' && "$(cat "$OLD")" == "$before" ]]; check "written only to the new path" $?
[[ "$(stat -c '%U %a' /var/lib/clustereye-upgrade "$NEW")" == $'root 755\nroot 644' ]]; check "root-owned and readable by the API" $?
rm -rf /var/lib/clustereye-upgrade
(umask 077; lib download::write_installed_versions 1 2)
[[ "$(stat -c %a /var/lib/clustereye-upgrade)" == 755 ]]; check "directory readable whatever root's umask" $?
rm "$NEW"

printf 'api=7.7.7\n' > "$T/override"
OUT="$(CE_VERSIONS_FILE=$T/override lib download::installed_version api)"; [[ "$OUT" == 7.7.7 ]]; check "CE_VERSIONS_FILE honoured under CE_TESTING=1" $?
OUT="$(CE_TESTING= CE_VERSIONS_FILE=$T/override lib download::installed_version api)"; [[ -z "$OUT" ]]; check "CE_VERSIONS_FILE ignored otherwise" $?
finish
