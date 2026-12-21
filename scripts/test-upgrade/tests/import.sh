#!/usr/bin/env bash
# package::import — copying from a directory whose owner may change it meanwhile.
source /repo/scripts/test-upgrade/helpers.sh
export CE_IMPORT_TIMEOUT=2
I=/var/lib/clustereye-upgrade/package
W=$(mktemp -d /srv/ce.XXXXXX); chmod 0755 "$W"
getent passwd admin1 >/dev/null || useradd --system --user-group --no-create-home admin1
make_package "$W/good" 1.6.82 1.6.91
mkdir -p "$T/ishim"
n=0
# A fresh package $P of user admin1, in a directory of theirs.
copy() { n=$((n + 1)); mkdir "$W/u$n"; P="$W/u$n/pkg"; cp -R "$W/good" "$P"; chown -R admin1 "$W/u$n"; rm -f /run/ce-test/ishim/*; }
# Runs <body> in place of <cmd> when a library calls it; "real" is the real one.
shim() { # <cmd> <body>
  printf '#!/bin/bash\nreal() { /usr/bin/%s "$@"; }\n%s\n' "$1" "$2" > "$T/ishim/$1"; chmod 0755 "$T/ishim/$1"
}
import() {
  local t=$SECONDS
  IMPORTED="$(PATH="$T/ishim:$PATH" lib package::import "$P" 2>"$T/import.err")"; RC=$?
  TOOK=$((SECONDS - t)); OUT="$IMPORTED$(/usr/bin/cat "$T/import.err")"
}
refused() { # <name> <text>
  import
  [[ $RC == 1 && -z "$IMPORTED" && "$OUT" == *"$2"* && "$OUT" != *"Command failed"* && ! -e $I && $TOOK -lt 20 ]]
  local rc=$?
  [[ $rc == 0 ]] || OUT="$OUT"$'\n'"rc=$RC took=${TOOK}s copy: $(ls -A $I 2>&1 | tr '\n' ' ')"
  check "$1; no copy left" "$rc"
}
add_listed() { # <name> <size>: one more listed file
  truncate -s "$2" "$P/$1"; echo "$(printf 'a%.0s' {1..64})  $1" >> "$P/SHA256SUMS"
}

# ── Works ──
copy; import
[[ $RC == 0 && "$IMPORTED" == "$I" ]] && diff -r "$W/good" "$I" >/dev/null; check "package of a normal user imported whole" $?
run lib package::validate "$I"; [[ $RC == 0 ]]; check "and valid" $?
[[ -z "$(find $I ! -user root -o -perm /077)" ]]; check "every copied file and directory is root-only" $?
copy; chown -R root "$W/u$n"; import; [[ $RC == 0 ]]; check "package of root imported" $?
copy; chmod 0700 "$P"; import; [[ $RC == 0 ]]; check "private directory of its owner imported" $?

# ── Root as the owner counts only where nobody else can swap the directory ──
copy; chown -R root "$P"
refused "root's package below a normal user's directory refused" "unpack"
[[ "$OUT" == *"$W/u$n "* ]]; check "and the directory is named" $?
copy; chown -R root "$W/u$n"; chmod 0777 "$W/u$n"; refused "root's package in a world-writable directory refused" "unpack"
copy; chown -R root "$W/u$n"; chmod 1777 "$W/u$n"; refused "root's package in a sticky directory (like /tmp) refused" "unpack"
copy; mkdir -p /root/private2
shim stat 'if [[ "$*" == *"%U"*SRCDIR ]]; then mv SRCDIR SRCDIR.real; ln -s /root/private2 SRCDIR; real -L "$@"; unlink SRCDIR; mv SRCDIR.real SRCDIR; exit 0; fi
real "$@"'
sed -i "s#SRCDIR#$P#g" "$T/ishim/stat"
refused "directory that looks like root's only while its owner is read: refused" "unpack"

# ── Changes during the copy ──
copy; echo precious > /root/victim
runuser -u admin1 -- ln -sf /root/victim "$P/lib/common.sh"
refused "listed file that is a link refused" "lib/common.sh"
dup() { # <types>: the directory listing names lib/common.sh once per type
  OUT="$(lib eval "$(declare -f package_dup); package_dup '$1' '$P'" 2>&1)"; RC=$?
}
package_dup() {
  local types="$1"
  eval "$(declare -f package::_list_as | sed '1s/.*/real_list ()/')"
  eval "package::_list_as() { real_list \"\$@\"; for t in $types; do printf '%s lib/common.sh\\0' \$t; done; }"
  package::import "$2"
}
copy; dup "l f"; [[ $RC == 1 && "$OUT" == *lib/common.sh* && ! -e $I ]]; check "name listed twice, as a link and a file: refused" $?
copy; dup "f f"; [[ $RC == 0 && ! -L $I/lib/common.sh ]] && diff -r "$W/good" $I >/dev/null; check "name listed twice as a file: copied once" $?
[[ "$(/usr/bin/cat /root/victim)" == precious ]]; check "the root file was never written" $?
copy; tail -n 1 "$P/SHA256SUMS" >> "$P/SHA256SUMS"; refused "file twice in SHA256SUMS refused" "SHA256SUMS"
for alias in lib//x lib/./x lib/; do
  copy; echo "$(printf 'a%.0s' {1..64})  $alias" >> "$P/SHA256SUMS"; refused "path $alias in SHA256SUMS refused" "SHA256SUMS"
done

rm -rf /root/private; cp -R "$W/good" /root/private; chmod -R go= /root/private; echo topsecret >> /root/private/upgrade.sh
swap='if [[ "$*" == *SRCDIR* && "$*" != *SHA256SUMS && ! -L SRCDIR ]]; then mv SRCDIR SRCDIR.real; ln -s /root/private SRCDIR; fi
real "$@"'
copy; shim cat "${swap//SRCDIR/$P}"; shim cp "${swap//SRCDIR/$P}"
refused "directory swapped for a link during the copy refused" "Permission denied"
[[ -L "$P" && "$OUT" != *topsecret* ]]; check "(the swap did happen)" $?

for f in SHA256SUMS manifest.json lib/common.sh; do
  copy; rm "$P/$f"; mkfifo "$P/$f"; chown admin1 "$P/$f"
  # Listed as a regular file, as if it was exchanged after the listing.
  shim bash '[[ "$(id -un)" == admin1 ]] && { real "$@" | sed -z "s/^o /f /"; exit; }
exec /usr/bin/bash "$@"'
  refused "FIFO in place of $f ends by the timeout" "timed out"
  ! pgrep -u admin1 >/dev/null; check "and leaves no process behind" $?
done
copy; shim cat '[[ "$(id -un)" == admin1 ]] || exec /usr/bin/cat "$@"
trap "" TERM HUP; while :; do sleep 1; done'
refused "reader that ignores SIGTERM ends" "timed out"
copy; shim cat '[[ "$(id -un)" == admin1 ]] && { setsid sleep 60 & }
real "$@"'
refused "reader that leaves the pipe open ends" "timed out"
pkill -u admin1
copy; shim cat '[[ "$(id -un)" == admin1 && "$*" == *common.sh ]] && { real "$@" | head -c 100; exit 0; }
real "$@"'
refused "short read that reports success refused" "lib/common.sh"
copy; shim cat '[[ "$(id -un)" == admin1 && "$*" == *common.sh ]] && { real "$@" | head -c 100; exit 1; }
real "$@"'
refused "short read that fails refused" "lib/common.sh"

# ── Limits ──
copy; add_listed big 301M; refused "listed file over 300 MB refused" "big"
copy; for i in 1 2 3; do add_listed "big$i" 250M; done; refused "files over 600 MB in total refused" "big3"
copy; for i in $(seq 1 200); do add_listed "f$i" 1; done; refused "more than 200 files refused" "200"
for f in SHA256SUMS manifest.json manifest.json.asc; do
  copy; truncate -s 1100K "$P/$f"; refused "$f over 1 MB refused" "$f"
done
copy; shim bash '[[ "$(id -un)" == admin1 ]] && exec yes "f lib/common.sh" | tr "\n" "\0"
exec /usr/bin/bash "$@"'
refused "endless directory listing refused" "list"
copy; shim bash '[[ "$(id -un)" == admin1 ]] && { printf "f \0"; exit; }
exec /usr/bin/bash "$@"'
refused "listing with an empty name refused" "not allowed"
[[ "$OUT" != *subscript* ]]; check "without a bash error" $?
copy; mkdir "$P/more"; (cd "$P/more" && seq 1 60000 | sed 's/^/a-rather-long-file-name-/' | xargs touch)
refused "package unpacked among many other files refused, naming one" "more/a-rather"
copy; chown -R 54321 "$P"
refused "owner without a user name refused, with the fix" "chown -R root:root"
finish
