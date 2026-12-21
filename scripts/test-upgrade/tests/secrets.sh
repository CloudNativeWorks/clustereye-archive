#!/usr/bin/env bash
# secrets::* — secrets.env is parsed, never sourced, and only touched as clustereye.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
ENVF=/etc/clustereye/secrets.env

run lib secrets::get DB_PASSWORD
[[ $RC == 0 && "$OUT" == 'p$a#s "x"' ]]; check 'DB_PASSWORD p$a#s "x" returned unchanged' $?
cat >> "$ENVF" <<'ENV'
A="double q"
B='single q'
C="
D="mixed'
E=
F=a=b=c
G=$(touch /run/ce-test/executed)`touch /run/ce-test/executed`
#H=commented
XDB_HOST=other
I=first
I=last
J=no newline at the end
ENV
truncate -s -1 "$ENVF"
get_all() { for k in A B C D E F G H DB_HOST I J NOPE; do echo "[$(secrets::get "$k")]"; done; }
run lib eval "$(declare -f get_all); get_all"
[[ "$OUT" == $'[double q]\n[single q]\n["]\n["mixed\']\n[]\n[a=b=c]\n[$(touch /run/ce-test/executed)`touch /run/ce-test/executed`]\n[]\n[localhost]\n[last]\n[no newline at the end]\n[]' ]]
check "quotes, empty, =, commands, comments, duplicates, missing" $?
[[ ! -e $T/executed ]]; check "nothing in secrets.env is executed" $?

run lib secrets::set DB_PASSWORD 'n&w|\1 $x "y"'
[[ $RC == 0 && -z "$OUT" && "$(lib secrets::get DB_PASSWORD)" == 'n&w|\1 $x "y"' && "$(lib secrets::get J)" == "no newline at the end" ]]
check "set replaces a value with special characters, keeps the rest" $?
run lib secrets::set NEW_KEY v
[[ $RC == 0 && "$(lib secrets::get NEW_KEY)" == v && "$(stat -c '%U:%G %a' "$ENVF")" == "clustereye:clustereye 600" ]]
check "set appends a missing key; file stays clustereye 0600" $?

# Password never on a command line: every exec is logged through a runuser shim.
mkdir -p "$T/shim"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> /run/ce-test/argv.log\nexec /usr/sbin/runuser "$@"\n' > "$T/shim/runuser"
[[ -x /usr/sbin/runuser ]] || sed -i 's#/usr/sbin/runuser#/sbin/runuser#' "$T/shim/runuser"
chmod 0755 "$T/shim/runuser"
PATH="$T/shim:$PATH" lib secrets::set DB_PASSWORD hunter2
[[ -s $T/argv.log ]] && ! grep -q hunter2 "$T/argv.log"; check "set passes the value on stdin, not as an argument" $?
[[ "$(lib secrets::get DB_PASSWORD)" == hunter2 ]]; check "and still writes it" $?

# The directory's owner swaps the file for a link to a root-only file.
cp "$ENVF" "$T/good.env"
printf 'DB_PASSWORD=rootsecret\n' > /root/target; chmod 0600 /root/target
runuser -u clustereye -- ln -sf /root/target "$ENVF"
run lib secrets::get DB_PASSWORD
[[ $RC != 0 && "$OUT" != *rootsecret* ]]; check "link to a root-only file is not read" $?
run lib secrets::set DB_PASSWORD x
[[ $RC != 0 && "$(cat /root/target)" == DB_PASSWORD=rootsecret ]]; check "link to a root-only file is not written" $?
runuser -u clustereye -- bash -c "rm $ENVF; mkfifo $ENVF"
run timeout 30 bash -c "$(declare -f lib); SRC=$SRC; lib secrets::get DB_PASSWORD"
[[ $RC != 0 && $RC != 124 ]]; check "FIFO does not hang the script" $?
runuser -u clustereye -- bash -c "rm $ENVF; { echo DB_PASSWORD=x; head -c 1200000 /dev/zero | tr '\\0' y; } > $ENVF"
run lib secrets::get DB_PASSWORD; [[ $RC == 1 && "$OUT" != x ]]; check "secrets.env over 1 MB refused, not cut" $?
before=$(stat -c %s "$ENVF"); run lib secrets::set DB_PASSWORD z; [[ $RC == 1 && "$(stat -c %s "$ENVF")" == "$before" ]]; check "and not rewritten" $?
mkdir -p "$T/sshim"; printf '#!/bin/bash\n[[ $(id -un) == clustereye ]] || exec /usr/bin/cat "$@"\ntrap "" TERM; while :; do sleep 1; done\n' > "$T/sshim/cat"; chmod 0755 "$T/sshim/cat"
start=$SECONDS; OUT="$(PATH="$T/sshim:$PATH" lib secrets::get DB_PASSWORD 2>&1)"; RC=$?
[[ $RC == 1 && $((SECONDS - start)) -lt 25 ]] && ! pgrep -u clustereye -f sshim >/dev/null; check "reader that ignores SIGTERM is stopped by root" $?
runuser -u clustereye -- rm "$ENVF"

# Install-time writers.
run lib secrets::generate
[[ $RC == 0 && "$(stat -c '%U:%G %a' "$ENVF")" == "clustereye:clustereye 600" && "$(lib secrets::get JWT_SECRET_KEY)" =~ ^[0-9a-f]{32}$ ]]
check "generate writes secrets.env as clustereye" $?
run lib secrets::write_db_fields db.example 5433 u 'p$a "q"' name require
[[ $RC == 0 && "$(lib secrets::get DB_PASSWORD)" == 'p$a "q"' && "$(lib secrets::get DB_SSLMODE)" == require ]]
check "write_db_fields" $?
printf 'JWT_SECRET_KEY=$(touch /run/ce-test/executed)\n' >> "$ENVF"
run lib config::_render_server_yml
[[ $RC == 0 && ! -e $T/executed && "$(stat -c '%U:%G %a' /etc/clustereye/server.yml)" == "clustereye:clustereye 640" ]] \
  && grep -qF 'p$a "q"' /etc/clustereye/server.yml
check "server.yml rendered from parsed values, without running them" $?
runuser -u clustereye -- ln -s /root/target /etc/clustereye/server.yml.example
runuser -u clustereye -- ln -s /root/target /etc/clustereye/server.yml.example.tmp
run lib config::_render_server_yml
[[ $RC == 0 && "$(cat /root/target)" == DB_PASSWORD=rootsecret ]]; check "server.yml.example is not written through a link" $?
finish
