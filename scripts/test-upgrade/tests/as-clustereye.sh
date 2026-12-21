#!/usr/bin/env bash
# as_clustereye: the unprivileged child gets nothing of root's terminal.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
L="$T/tty.log"
reset_log() { : > "$L"; chmod 0666 "$L"; }

# Commands the libraries run as clustereye, replaced by ones that first report
# any terminal they can reach.
mkdir -p "$T/ttyshim"
cat > "$T/ttyshim/head" <<'SH'
#!/bin/bash
if [[ $(id -un) == clustereye ]]; then
  bad=""
  for fd in /proc/self/fd/*; do [[ "$(readlink "$fd")" == /dev/pts/* || "$(readlink "$fd")" == /dev/tty* ]] && bad+=" fd${fd##*/}"; done
  { : < /dev/tty; } 2>/dev/null && bad+=" /dev/tty"
  echo "${0##*/}:${bad:- none}" >> /run/ce-test/tty.log
fi
exec "/usr/bin/${0##*/}" "$@"
SH
chmod 0755 "$T/ttyshim/head"; cp "$T/ttyshim/head" "$T/ttyshim/cat"
PATH="$T/ttyshim:$PATH"
clean() { # <name> <commands that must have reported>
  local c ok=0
  for c in $2; do grep -qx "$c: none" "$L" || ok=1; done
  ! grep -qv ': none$' "$L" && [[ $ok == 0 ]]
  local rc=$?
  [[ $rc == 0 ]] || OUT="$OUT"$'\n'"$(/usr/bin/cat "$L")"
  check "$1" "$rc"
}
reset_log; on_tty lib secrets::get DB_HOST;            clean "secrets::get on a terminal" "cat"
[[ "$OUT" == *localhost* ]]; check "and it still prints the value" $?
reset_log; on_tty lib secrets::set DB_HOST h2;         clean "secrets::set on a terminal" "cat"
[[ "$(lib secrets::get DB_HOST)" == h2 ]]; check "and it still writes the value" $?
reset_log; on_tty lib download::hinted_version api;    clean "old versions marker on a terminal" "cat"
# A message may name it, but not with a command substitution in it.
runuser_lines() {
  grep -rnE '^[^#]*\brunuser ' "$SRC" --include='*.sh' | grep -vE '^[^:]*:[0-9]+: *log::[a-z]+ "([^"`$\]|[$][a-z_]+)*"$'
}
run runuser_lines
[[ "$(wc -l <<< "$OUT")" == 1 && "$OUT" == *lib/common.sh* ]]; check "runuser is called in one place only" $?

# The helper itself.
PATH="${PATH#*:}"
reset_log
on_tty lib as_clustereye bash -c 'ps -o tty= -p $$; readlink /proc/$$/fd/0 /proc/$$/fd/1 /proc/$$/fd/2; { : </dev/tty; } 2>/dev/null || echo no-tty'
[[ $RC == 0 && "$OUT" == *'?'* && "$OUT" == */dev/null* && "$OUT" == *no-tty* && "$OUT" != *pts* ]]; check "no controlling terminal, no terminal descriptor" $?
run lib as_clustereye bash -c 'id -un; exit 7'; [[ $RC == 7 && "$OUT" == clustereye* ]]; check "exit code and stdout passed through" $?
on_tty lib eval 'as_clustereye sh -c "exit 7" || echo "code $?"'; [[ "$OUT" == *"code 7"* ]]; check "exit code passed through on a terminal" $?
PGPASSWORD='p$a#s "x"' run lib as_clustereye sh -c 'printf %s "$PGPASSWORD"'; [[ "$OUT" == 'p$a#s "x"' ]]; check "exported variables kept" $?
lib as_clustereye head -c 300000 /dev/urandom > "$T/bytes"; [[ "$(stat -c %s "$T/bytes")" == 300000 ]]; check "binary stdout to a file opened by root" $?
OUT="$(echo rest-of-the-script | lib as_clustereye cat)"; [[ -z "$OUT" ]]; check "stdin is not handed over by default (curl | bash)" $?
OUT="$(echo data | lib as_clustereye --stdin cat)"; [[ "$OUT" == data ]]; check "--stdin hands over a pipe" $?
OUT="$(lib as_clustereye sh -c 'printf "why\033[31m\n" >&2; exit 3' 2>&1 >/dev/null)"
[[ "$OUT" == *why* && "$OUT" != *$'\e'* ]]; check "stderr reported on failure, without escape sequences" $?
OUT="$(lib as_clustereye sh -c 'printf "a\302\2331mb \304\237\n" >&2; exit 3' 2>&1)"
[[ "$OUT" == *$'a1mb \xc4\x9f'* ]]; check "UTF-8 C1 control removed, other UTF-8 kept" $?
OUT="$(lib as_clustereye sh -c 'printf "a\2331mb\n" >&2; exit 3' 2>&1)"
[[ "$OUT" == *a1mb* ]] && ! LC_ALL=C grep -q $'\x9b' <<< "$OUT"; check "raw 8-bit C1 control removed" $?
OUT="$(lib as_clustereye sh -c 'head -c 1000000 /dev/zero | tr "\0" x >&2; exit 3' 2>&1)"
[[ ${#OUT} -gt 100 && ${#OUT} -lt 10000 ]]; check "one very long stderr line is cut" $?
# Root keeps only the end of stderr, and does not wait for who still holds it.
mkdir -p "$T/tmp"; TMPDIR="$T/tmp" lib as_clustereye sh -c 'head -c 50000000 /dev/zero >&2; echo the-end >&2; sleep 2; exit 3' > "$T/flood" 2>&1 & flood=$!
sleep 1.5; size=$(du -sk "$T/tmp" | cut -f1); wait $flood; RC=$?; OUT="$(cat "$T/flood") (rc=$RC, $size KB)"
[[ $RC == 3 && $size -lt 100 && "$OUT" == *the-end* && -z "$(ls -A "$T/tmp")" ]]; check "endless stderr does not fill root's disk" $?
t=$SECONDS; lib as_clustereye sh -c 'echo why >&2; setsid sleep 30 & exit 3' > "$T/held" 2>&1; RC=$?; t=$((SECONDS - t)); OUT="$(cat "$T/held") (rc=$RC, $t s)"
[[ $RC == 3 && $t -lt 8 ]]; check "a process that keeps stderr open does not keep root waiting" $?
pkill -u clustereye sleep
run lib eval 'f=$(mktemp); run_as --pid-file "$f" clustereye true; [[ ! -s "$f" ]]'; [[ $RC == 0 ]]; check "the pid file is emptied when the command has ended" $?
run lib eval 'exec 9>/root/lock; as_clustereye sh -c "ls /proc/\$\$/fd | tr \"\n\" \" \""'
[[ $RC == 0 && "$OUT" == "0 1 2 "* && "$OUT" != *9* ]]; check "other descriptors of root (a lock file) are not inherited" $?

# write_as_clustereye: the other user cannot keep root waiting.
stuck() { # <name> <body of mktemp, run as clustereye>
  mkdir -p "$T/wshim"
  printf '#!/bin/bash\n[[ $(id -un) == clustereye ]] || exec /usr/bin/mktemp "$@"\n%s\n' "$2" > "$T/wshim/mktemp"; chmod 0755 "$T/wshim/mktemp"
  local t=$SECONDS
  # More than a pipe holds, so that the sender blocks as well. Output goes to a
  # file: a process left behind must not keep this test waiting either.
  PATH="$T/wshim:$PATH" timeout -k 1 60 bash -c 'source "$1/lib/common.sh"
    head -c 500000 /dev/zero | tr "\0" x | write_as_clustereye /etc/clustereye/stuck 0600 || { echo refused; exit 1; }' w "$SRC" > "$T/stuck.log" 2>&1; RC=$?
  OUT="$(cat "$T/stuck.log")"
  t=$((SECONDS - t)); OUT+=" (rc=$RC, $t s)"
  [[ $RC == 1 && "$OUT" == *"timed out"*refused* && "$OUT" != *"Command failed"* && $t -lt 30 && ! -e /etc/clustereye/stuck ]]; check "$1" $?
  pkill -KILL -u clustereye sleep; pkill -KILL -u clustereye -f 'wshim|stuck'
}
stuck "write_as_clustereye: shell that stops itself" 'kill -STOP $PPID; kill -STOP $$'
stuck "write_as_clustereye: shell that ignores TERM" 'trap "" TERM HUP; while :; do sleep 1; done'
stuck "write_as_clustereye: process that keeps every descriptor open" 'setsid sleep 100 & kill -STOP $PPID; sleep 100'
on_tty lib eval 'head -c 300000 /dev/zero | write_as_clustereye /etc/clustereye/big 0640 && echo fine'
[[ $RC == 0 && "$OUT" == *fine* && "$(stat -c '%U %a %s' /etc/clustereye/big)" == "clustereye 640 300000" ]]; check "write_as_clustereye still writes, also on a terminal" $?
finish
