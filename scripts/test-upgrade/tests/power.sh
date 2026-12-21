#!/usr/bin/env bash
# What a power failure can leave of the nginx configuration, and the copies of
# old files that an upgrade keeps.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
CONF=/etc/nginx/conf.d/clustereye.conf
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1
fresh() { install_old 1.6.81 1.6.90; state > "$T/before"; }
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }

# ── The copy and the new file are on disk before nginx reads it ──
fresh; for c in sync cp install nginx; do real=$(type -P $c); fake $c <<< "exec $real \"\$@\""; done
fake_log > /dev/null; run lib eval 'tls::migrate; nginx::refresh'; fake_log > "$T/calls"; no_fakes
at() { grep -nE -m 1 -- "$1" "$T/calls" | cut -d: -f1; }
OUT=$(cat "$T/calls"); b=$(at '^sync .*clustereye\.conf\.bak') i=$(at '^install .*clustereye\.conf$') s=$(at '^sync .*/clustereye\.conf( |$)')
[[ $RC == 0 && -n "$b" && -n "$i" && -n "$s" && $b -lt $i && $i -lt $s ]]; check "the copy is flushed before the new file is written, and that one afterwards" $?

# ── A clustereye.conf without content ──
for c in empty NUL; do
  fresh; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh" --no-backup
  if [[ $c == empty ]]; then : > $CONF; else head -c 3000 /dev/zero > $CONF; fi
  run bash "$PKG/upgrade.sh" --recover
  [[ $RC == 3 && "$OUT" != *"was changed after"* && "$OUT" == *"is empty, as a power failure"* ]] && ! compgen -G "$CONF.kept.*" > /dev/null && same; check "$c: not taken for a change, and the previous one is back" $?
done
fresh; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh" --no-backup; echo '# mine' >> $CONF; run bash "$PKG/upgrade.sh" --recover
[[ $RC == 3 ]] && grep -q '# mine' $CONF.kept.*; check "a real change is still kept" $?

# ── An administrator's server names, through a whole upgrade and a restore ──
named() { fresh; sed -i "0,/server_name _;/s//server_name ce.example.com www.example.com;/" $CONF; systemctl reload nginx; state > "$T/before"; }
named; run bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 0 && "$(grep -oE 'server_name .*;' $CONF)" == $'server_name ce.example.com www.example.com;\nserver_name _;' ]]; check "an upgrade keeps the server names" $?
named; api_behaviour crash 1.6.82; run bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 3 ]] && same; check "and so does a failed one" $?

# ── The old includes ──
E=/etc/clustereye
kept() { D=$(compgen -G "$U/nginx-includes-*"); [[ -n "$D" && "$D" != *$'\n'* ]]; }
fresh; echo '# my rule' >> $E/nginx-locations.inc; cp $E/nginx-*.inc "$T/"; run bash "$PKG/upgrade.sh" --no-backup
[[ $RC == 0 && ! -e $E/nginx-locations.inc && ! -e $E/nginx-security-headers.inc ]] && kept && cmp -s $D/nginx-locations.inc "$T/nginx-locations.inc" && cmp -s $D/nginx-security-headers.inc "$T/nginx-security-headers.inc"; check "upgrade: both old includes are kept as they were" $?
[[ "$OUT" == *"$D"* && "$(stat -c '%U:%G %a' $D $D/*)" == $'root:root 700\nroot:root 600\nroot:root 600' ]]; check "root only, and the output says where" $?
! /usr/sbin/nginx -T 2>/dev/null | grep -q 'my rule'; check "nginx does not read them" $?
run bash "$PKG/upgrade.sh" --recover; kept; check "not a second time" $?
fresh; api_behaviour crash 1.6.82; run bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 3 ]] && ! kept && same; check "a failed upgrade: they stay where they are" $?
remove() { rm -rf /var/lib/clustereye-upgrade/nginx-includes-*; run timeout 60 bash -c "$(declare -f lib); SRC=$SRC; lib nginx::remove_legacy_includes"; }
echo secret > /root/secret; chmod 0600 /root/secret
fresh; run lib eval 'nginx::detect_listen; tls::migrate; nginx::refresh'   # nginx does not use the old ones any more
rm $E/nginx-*.inc; runuser -u clustereye -- ln -s /root/secret $E/nginx-locations.inc; runuser -u clustereye -- mkfifo $E/nginx-security-headers.inc; remove
[[ $RC == 0 && ! -L $E/nginx-locations.inc && ! -e $E/nginx-security-headers.inc && -e /root/secret ]] && ! kept; check "a link and a FIFO: not read, removed" $?
runuser -u clustereye -- sh -c "head -c 2000000 /dev/zero > $E/nginx-locations.inc; echo ok > $E/nginx-security-headers.inc"; remove
[[ $RC == 0 && -s $E/nginx-locations.inc && "$OUT" == *"Could not keep a copy"* ]] && kept && [[ "$(ls $D)" == nginx-security-headers.inc ]]; check "too large: stays, and the output says so" $?
install -o root -m 0600 /root/secret $E/nginx-locations.inc; remove; [[ $RC == 0 && -e $E/nginx-locations.inc && "$OUT" != *secret$'\n'* ]]; check "one that clustereye cannot read: stays" $?
finish
