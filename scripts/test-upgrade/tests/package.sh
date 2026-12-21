#!/usr/bin/env bash
# package::* — validation of an unpacked package, version check, staging.
source /repo/scripts/test-upgrade/helpers.sh
W=$(mktemp -d /srv/ce.XXXXXX); chmod 0755 "$W"  # admin1 reads packages in it
PKG="$W/good"
make_package "$PKG" 1.6.82 1.6.91 $'Line one\nversion \e[31mred'
n=0
# A fresh copy of the good package in $P.
copy() { n=$((n + 1)); P="$W/p$n"; cp -R "$PKG" "$P"; }
refused() { # <name> <text expected in the reason>
  run lib package::validate "$P"
  [[ $RC == 1 && "$OUT" == *"$2"* && "$OUT" != *"Command failed"* ]]; check "$1" $?
}

# ── Accepted ──
run lib package::present "$PKG"; [[ $RC == 0 && -z "$OUT" ]]; check "present: package directory" $?
run lib package::present "$W"; [[ $RC != 0 ]]; check "present: no manifest" $?
run lib package::validate "$PKG"
[[ $RC == 0 && "$OUT" != *WARN* ]]; check "valid package accepted" $?
[[ "$OUT" != *red* ]]; check "release notes are not printed" $?
values() { for k in format api_version ui_version rollback_floor_api date nosuchkey; do echo "[$(package::value "$1" "$k")]"; done; }
run lib eval "$(declare -f values); values '$PKG'"
[[ "$OUT" == $'[1]\n[1.6.82]\n[1.6.91]\n[1.0.0]\n[2026-12-01]\n[]' ]]; check "value reads the manifest" $?
[[ -s "$PKG/UPGRADE.md" ]] && cmp -s "$PKG/UPGRADE.md" "$SRC/UPGRADE.md"; check "UPGRADE.md is in the package" $?
copy; rm "$P/UPGRADE.md"; sed -i '/UPGRADE.md/d' "$P/SHA256SUMS"; reseal "$P"
run lib package::validate "$P"; [[ $RC == 0 ]]; check "a package made without it stays valid" $?
(cd "$W" && run lib package::validate good; [[ $RC == 0 ]]); check "relative directory accepted" $?

# ── Contents ──
copy; printf 'x' >> "$P/lib/backup.sh"
refused "changed byte in lib/backup.sh refused" "lib/backup.sh"
copy; : > "$P/api/clustereye-api.gz"
refused "truncated payload refused" "api/clustereye-api.gz"
copy; rm "$P/lib/common.sh"
refused "missing file refused" "lib/common.sh"
copy; sed -i '/lib\/backup.sh/d' "$P/SHA256SUMS"; rm "$P/lib/backup.sh"
refused "changed SHA256SUMS refused" "SHA256SUMS"
copy; mkdir "$P/lib/old"; echo x > "$P/lib/old/left over.sh"
refused "leftover file of an older package refused by name" "left"
copy; echo x > "$P/extra.sh"
refused "unlisted file refused by name" "extra.sh"
copy; printf x > "$P/"$'a\e[31m\nb'
refused "unlisted file with control characters refused" "not part of this package"
[[ "$OUT" != *$'\e'* ]]; check "its name is printed escaped" $?
copy; ln -s /etc/passwd "$P/lib/link"
refused "symlink refused by name" "lib/link"
copy; mv "$P/lib/backup.sh" "$W/same"; ln -s "$W/same" "$P/lib/backup.sh"
refused "listed file replaced by a symlink to equal content refused" "lib/backup.sh"
copy; mv "$P/lib" "$W/lib-aside"; ln -s "$W/lib-aside" "$P/lib"
refused "symlinked directory refused" "lib"
copy; mkfifo "$P/pipe"
refused "FIFO refused" "pipe"
copy; echo x > "$P/extra.sh"; ln -s "$P" "$W/dirlink"; P="$W/dirlink"
refused "unlisted file found through a symlinked package path" "extra.sh"

# ── SHA256SUMS that a signed manifest vouches for, but which is malformed ──
copy; echo secret > "$W/outside"; (cd "$P" && sha256sum ../outside >> SHA256SUMS); reseal "$P"
refused "path with .. refused" "SHA256SUMS"
copy; sha256sum /etc/passwd >> "$P/SHA256SUMS"; reseal "$P"
refused "absolute path refused" "SHA256SUMS"
copy; echo "garbage" >> "$P/SHA256SUMS"; reseal "$P"
refused "malformed line refused" "SHA256SUMS"
copy; rm "$P/ui/clustereye.tar.gz"; sed -i '/ui\/clustereye/d' "$P/SHA256SUMS"; reseal "$P"
refused "package without a UI refused" "ui/clustereye.tar.gz"

# ── Manifest ──
copy; rm "$P/manifest.json"
refused "missing manifest refused" "manifest.json"
copy; sed -i 's/"format": 1/"format": 2/' "$P/manifest.json"; sign_manifest "$P"
refused "unknown package format refused" "format"
copy; sed -i 's/"api_version": "1.6.82"/"api_version": "1.6.82;id"/' "$P/manifest.json"; sign_manifest "$P"
refused "malformed version refused" "api_version"

# ── Signature ──
copy; sed -i 's/1.6.82/1.6.99/' "$P/manifest.json"
refused "changed manifest refused" "signature"
copy; rm "$P/manifest.json.asc"
refused "missing signature refused" "manifest.json.asc"
copy; echo garbage > "$P/manifest.json.asc"
refused "garbage signature refused" "signature"
copy; sign_manifest "$P" "$OTHER_FPR"
refused "signature by an unknown key refused" "signature"
copy; test_gpg --armor --export "$TEST_FPR" "$OTHER_FPR" > "$W/both.asc"
cp "$SRC/lib/release-key.asc" "$W/key.bak"; cp "$W/both.asc" "$SRC/lib/release-key.asc"
sign_manifest "$P" "$OTHER_FPR"
refused "signature by another key in the key file refused" "signature"
cp "$W/key.bak" "$SRC/lib/release-key.asc"
copy; sign_manifest "$P" "$TEST_FPR" --faked-system-time 20991231T000000! 2>/dev/null
run lib package::validate "$P"; [[ $RC == 0 ]]; check "server clock behind the signature date accepted" $?
for v in "" 0 yes; do
  OUT="$(CE_TESTING=$v lib package::validate "$PKG" 2>&1)"; RC=$?
  [[ $RC == 1 && "$OUT" == *signature* ]]; check "CE_RELEASE_FPR ignored with CE_TESTING='$v'" $?
done
fpr=$(test_gpg --show-keys --with-colons "$REPO/deploy/standalone/lib/release-key.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10 }')
[[ "$fpr" == 447CFB9BD464F747866117157E12CCDFEDF9400F ]]; check "shipped release-key.asc is the release key, alone" $?
grep -q 447CFB9BD464F747866117157E12CCDFEDF9400F "$SRC/lib/package.sh"; check "the same fingerprint is pinned in package.sh" $?

# ── Without gpg ──
hide_cmd gpg
run lib package::validate "$PKG"
[[ $RC == 0 && "$OUT" == *WARN*"NOT checked"* && "$OUT" == *"sha256 of the .ceupdate file"* && "$OUT" != *manifest* ]] && ! grep -qE '[0-9a-f]{64}' <<< "$OUT"
check "no gpg: warns, refers to the published checksum of the package, continues" $?
copy; printf 'x' >> "$P/lib/backup.sh"
refused "no gpg: changed file still refused" "lib/backup.sh"
copy; rm "$P/manifest.json.asc"
refused "no gpg: missing signature still refused" "manifest.json.asc"
unhide_cmd gpg

# ── When gpg itself is the problem, say so ──
mkdir -p "$T/shim"
P="$PKG"
shim_gpg() { printf '#!/bin/bash\n%s\n' "$1" > "$T/shim/gpg"; chmod 0755 "$T/shim/gpg"; }
shimmed() { # <name> <wanted text>
  OUT="$(PATH="$T/shim:$PATH" lib package::validate "$PKG" 2>&1)"; RC=$?
  [[ $RC == 1 && "$OUT" == *"$2"* && "$OUT" != *"not signed by ClusterEye"* ]]; check "$1" $?
}
shim_gpg 'exec /usr/bin/gpg --disable-pubkey-algo EDDSA "$@"'
shimmed "gpg without the key's algorithm: refused, not called a bad signature" "could not check"
shim_gpg 'for a; do [[ $a == --import ]] && exit 2; done; exec /usr/bin/gpg "$@"'
shimmed "release key cannot be imported: refused with its own message" "release key"
shim_gpg 'exit 127'
shimmed "gpg that does not run: refused with its own message" "release key"

# ── Ownership, and import of a package unpacked by a normal user ──
getent passwd admin1 >/dev/null || useradd --system --user-group --no-create-home admin1
copy; chown admin1 "$P/lib/common.sh"
refused "file owned by a normal user refused, with the fix" "chown -R root:root"
[[ "$OUT" == *lib/common.sh* ]]; check "and its name" $?
copy; chown admin1 "$P"; refused "package directory owned by a normal user refused" "chown -R root:root"
copy; chmod g+w "$P/ui"; refused "group-writable subdirectory refused" "chmod -R go-w"
copy; chmod o+w "$P/upgrade.sh"; refused "world-writable file refused" "upgrade.sh"

I=/var/lib/clustereye-upgrade/package
import() { IMPORTED="$(lib package::import "$1" 2>"$T/import.err")"; RC=$?; OUT="$IMPORTED$(cat "$T/import.err")"; }
copy; chown -R admin1 "$P"; chmod -R g+w "$P"
import "$P"
[[ $RC == 0 && "$IMPORTED" == "$I" ]]; check "import prints the copy's path and nothing else" $?
[[ "$(stat -c '%U %a' $I $I/lib $I/lib/common.sh)" == $'root 700\nroot 700\nroot 600' ]]; check "the copy is root-only" $?
run lib package::validate "$IMPORTED"; [[ $RC == 0 ]]; check "package of a normal user validates after import" $?
run lib package::stage_api "$IMPORTED"; [[ $RC == 0 ]]; check "and can be staged" $?
import "$I"; [[ $RC == 0 && "$IMPORTED" == "$I" && -s $I/manifest.json ]]; check "importing the copy itself keeps it" $?
echo x > $I/left-from-before; import "$P"; [[ $RC == 0 && ! -e $I/left-from-before ]]; check "an earlier copy is replaced" $?
(umask 000; import "$P"; [[ $RC == 0 && "$(stat -c %a $I/manifest.json)" == 600 ]]); check "root-only whatever the umask" $?
import_refused() { # <name> <text>
  import "$P"; [[ $RC == 1 && -z "$IMPORTED" && "$OUT" == *"$2"* && "$OUT" != *"Command failed"* ]]; check "$1" $?
}
copy; ln -s /etc/shadow "$P/lib/x"; import_refused "import refuses a link by name" "lib/x"
copy; echo x > "$P/notes.txt"; import_refused "import refuses an unlisted file by name" "notes.txt"
copy; mv "$P/SHA256SUMS" "$W/sums"; ln -s "$W/sums" "$P/SHA256SUMS"; import_refused "import refuses a linked SHA256SUMS" "SHA256SUMS"
copy; rm "$P/manifest.json"; import_refused "import refuses a directory without a manifest" "manifest.json"
copy; rm "$P/SHA256SUMS"; import_refused "import refuses a directory without SHA256SUMS" "SHA256SUMS"
import "$W/nonexistent"; [[ $RC == 1 && -z "$IMPORTED" ]]; check "import of a missing directory fails" $?

# ── check_newer ──
install -d /var/lib/clustereye-upgrade
rm -f /usr/local/bin/clustereye-api /etc/clustereye/installed-versions
newer() { # <name> <expected rc> <text> <api> <ui>
  printf 'api=%s\nui=%s\n' "$4" "$5" > /var/lib/clustereye-upgrade/installed-versions
  run lib package::check_newer "$PKG"
  [[ $RC == "$2" && "$OUT" == *"$3"* && "$OUT" != *"Command failed"* ]]; check "$1" $?
}
newer "newer pair accepted"                     0 ""       1.6.81 1.6.90
newer "newer API with the same UI accepted"     0 ""       1.6.81 1.6.91
newer "newer UI with the same API accepted"     0 ""       1.6.82 1.6.90
newer "numbers compared as numbers"             0 ""       1.6.9  1.6.10
newer "older API with a newer UI refused"       1 "1.7.0"  1.7.0  1.6.90
newer "older UI with a newer API refused"       1 "1.10.0" 1.6.81 1.10.0
newer "same pair refused"                       1 "already installed" 1.6.82 1.6.91
newer "unknown API version on a console: warning names it, continues" 0 "installed api version" unknown 1.6.90
CE_UNATTENDED=1 newer "unknown API version with CE_UNATTENDED=1 refused" 1 "api" unknown 1.6.90
CE_UNATTENDED=1 newer "known versions with CE_UNATTENDED=1 accepted" 0 "" 1.6.81 1.6.90
newer "unknown API version, older UI refused"   1 "1.6.92" unknown 1.6.92
newer "installed pre-release of the same numbers is not older" 1 "already installed" 1.6.82-rc1 1.6.91

# ── Staging ──
install -d /usr/share/clustereye/web /usr/local/bin
echo old > /usr/share/clustereye/web/index.html; echo old > /usr/local/bin/clustereye-api
mkdir -p /usr/share/clustereye/web.new; echo stale > /usr/share/clustereye/web.new/stale.js
run lib eval "umask 077; package::stage_api '$PKG'; package::stage_ui '$PKG'"
[[ $RC == 0 ]]; check "stage_api and stage_ui succeed" $?
cmp -s <(fake_api 1.6.82) /usr/local/bin/clustereye-api.new \
  && [[ "$(stat -c '%a %U' /usr/local/bin/clustereye-api.new)" == "755 root" ]]
check "staged API is the packaged binary, root 0755" $?
[[ "$(cat /usr/share/clustereye/web.new/index.html)" == *1.6.91* && ! -e /usr/share/clustereye/web.new/stale.js \
  && "$(stat -c '%a %U' /usr/share/clustereye/web.new /usr/share/clustereye/web.new/index.html)" == $'755 root\n644 root' ]]
check "staged UI is the packaged one, without leftovers, readable by nginx" $?
[[ "$(cat /usr/share/clustereye/web/index.html /usr/local/bin/clustereye-api)" == $'old\nold' ]]
check "staging leaves the installed files alone" $?
copy; echo garbage > "$P/ui/clustereye.tar.gz"; echo garbage > "$P/api/clustereye-api.gz"
run lib package::stage_api "$P"; [[ $RC == 1 && ! -e /usr/local/bin/clustereye-api.new ]]; check "unreadable API archive: fails, nothing staged" $?
run lib package::stage_ui "$P"; [[ $RC == 1 && ! -e /usr/share/clustereye/web.new ]]; check "unreadable UI archive: fails, nothing staged" $?
finish
