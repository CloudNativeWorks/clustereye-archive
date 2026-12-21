#!/usr/bin/env bash
# tls::* — the certificate lives in the root-owned /etc/nginx/clustereye/tls.
source /repo/scripts/test-upgrade/helpers.sh
export CE_PORT=443 CE_HTTP_PORT=80
OLD=/etc/clustereye/tls NEW=/etc/nginx/clustereye/tls CONF=/etc/nginx/conf.d/clustereye.conf
K="$T/keys"; mkdir -p "$K" "$T/tshim"
mk() { # <name> <openssl req key options...>
  openssl req -x509 -nodes -days 2 -subj "/CN=$1" -keyout "$K/$1.key" -out "$K/$1.crt" "${@:2}" 2>/dev/null
}
mk rsa -newkey rsa:2048
mk ec -newkey ec -pkeyopt ec_paramgen_curve:prime256v1
openssl ecparam -name prime256v1 -genkey -out "$K/ecp.key" 2>/dev/null  # starts with EC PARAMETERS
openssl req -x509 -new -key "$K/ecp.key" -days 2 -subj /CN=ecp -out "$K/ecp.crt" 2>/dev/null
openssl pkey -in "$K/rsa.key" -aes256 -passout pass:secret -out "$K/enc.key" 2>/dev/null

migrate() { run lib tls::migrate; }
apply() { run lib eval 'tls::migrate; nginx::refresh'; }
# fresh [pair]: an old server, optionally with another certificate.
fresh() {
  rm -f /run/ce-test/tshim/*
  install_old 1.6.81 1.6.90
  [[ -z "${1:-}" ]] || { cat "$K/$1.crt" > $OLD/server.crt; cat "$K/$1.key" > $OLD/server.key; }
}
refused() { # <name> <text...>: refused, and nothing created
  local rc=0 w; migrate
  [[ $RC == 1 && "$OUT" != *"Command failed"* && "$OUT" != *"PRIVATE KEY"* && ! -e $NEW && ! -e $NEW.new ]] || rc=1
  for w in "${@:2}"; do [[ "$OUT" == *"$w"* ]] || rc=1; done
  check "$1" $rc
}
modes() { stat -c '%U:%G %a' "$@" | tr '\n' ' '; }
conf_names() { grep -qE "^ *ssl_certificate +$1;" $CONF && grep -qE "^ *ssl_certificate_key +$2;" $CONF; }

# ── Files ──
for pair in "" rsa ecp; do
  fresh "$pair"; cp $OLD/server.* "$T/"; apply
  [[ $RC == 0 && "$OUT" != *WARN* ]] && cmp -s "$T/server.crt" $NEW/server.crt && cmp -s "$T/server.key" $NEW/server.key \
    && conf_names $NEW/server.crt $NEW/server.key
  check "certificate moved, nginx uses it (${pair:-the one of the installer})" $?
done
[[ "$(modes $NEW $NEW/server.crt $NEW/server.key)" == "root:root 755 root:root 644 root:root 600 " ]]; check "owner and modes" $?
[[ -e $OLD/server.key && ! -e $NEW.new ]]; check "the old folder stays for a restore, no temporary folder" $?
run served_ui; [[ "$OUT" == *1.6.90* ]]; check "nginx serves with the new paths" $?
fresh; (umask 077; apply; [[ $RC == 0 && "$(modes $NEW $NEW/server.crt)" == "root:root 755 root:root 644 " ]]); check "modes do not depend on the umask" $?
fresh; mkdir -p $NEW.new; echo junk > $NEW.new/server.crt; apply; [[ $RC == 0 && ! -e $NEW.new ]]; check "leftover of an interrupted run replaced" $?
fresh; install -d $NEW; apply; [[ $RC == 0 && -s $NEW/server.key ]]; check "empty new folder filled" $?
fresh; mv $OLD/server.crt $OLD/company.crt; mv $OLD/server.key $OLD/company.key
sed -i "s#$OLD/server#$OLD/company#" $CONF; apply
[[ $RC == 0 && -s $NEW/server.crt ]] && conf_names $NEW/server.crt $NEW/server.key; check "other file names in the old folder moved" $?
fresh; sed -i "s#$OLD/server.crt#\"$OLD/server.crt\"#; s#$OLD/server.key#'$OLD/server.key'#" $CONF; apply
[[ $RC == 0 ]] && cmp -s "$T/tls.key" $NEW/server.key && conf_names $NEW/server.crt $NEW/server.key; check "quoted paths in the old folder moved" $?
openssl req -new -key "$K/ec.key" -subj /CN=exp -out "$K/exp.csr" 2>/dev/null
expired() { openssl x509 -req -in "$K/exp.csr" -signkey "$K/ec.key" -out "$K/exp.crt" "$@" 2>/dev/null; }
expired -days -1 || expired -not_before 20200101000000Z -not_after 20200102000000Z  # newer openssl
fresh
cat "$K/exp.crt" > $OLD/server.crt; cat "$K/ec.key" > $OLD/server.key
migrate; [[ $RC == 0 && -s "$K/exp.crt" ]] && ! openssl x509 -checkend 0 -noout -in $NEW/server.crt >/dev/null; check "expired certificate moved" $?

# ── Links ──
certbot() { # /etc/letsencrypt as certbot leaves it, with the pair <name>
  rm -rf /etc/letsencrypt; mkdir -p /etc/letsencrypt/{live,archive}/ce
  cp "$K/$1.crt" /etc/letsencrypt/archive/ce/fullchain1.pem; cp "$K/$1.key" /etc/letsencrypt/archive/ce/privkey1.pem
  chmod 0600 /etc/letsencrypt/archive/ce/privkey1.pem
  ln -s ../../archive/ce/fullchain1.pem /etc/letsencrypt/live/ce/fullchain.pem
  ln -s ../../archive/ce/privkey1.pem /etc/letsencrypt/live/ce/privkey.pem
}
L=/etc/letsencrypt/live/ce
link() { ln -sfn "$1" $OLD/server.crt; ln -sfn "$2" $OLD/server.key; }
links_to() { [[ "$(readlink $NEW/server.crt)" == "$1" && "$(readlink $NEW/server.key)" == "$2" ]]; }
fresh; certbot ec; link $L/fullchain.pem $L/privkey.pem; apply
[[ $RC == 0 ]] && links_to $L/fullchain.pem $L/privkey.pem; check "certbot links kept, same targets" $?
fresh; link ../../letsencrypt/live/ce/fullchain.pem ../../letsencrypt/live/ce/privkey.pem; apply
[[ $RC == 0 ]] && links_to $L/fullchain.pem $L/privkey.pem; check "relative links stored as absolute ones" $?
cp "$K/rsa.crt" /etc/letsencrypt/archive/ce/fullchain2.pem; cp "$K/rsa.key" /etc/letsencrypt/archive/ce/privkey2.pem
ln -sfn ../../archive/ce/fullchain2.pem $L/fullchain.pem; ln -sfn ../../archive/ce/privkey2.pem $L/privkey.pem
run lib tls::remove_legacy; systemctl reload nginx; sleep 0.5
OUT="$OUT$(openssl s_client -connect 127.0.0.1:443 </dev/null 2>/dev/null | openssl x509 -noout -subject 2>&1)"
[[ ! -e $OLD && "$OUT" == *rsa* ]]; check "a renewal reaches nginx after the old folder is gone" $?
fresh ec; mv $OLD/server.crt $OLD/mine.crt; ln -s mine.crt $OLD/server.crt; mkdir $OLD/k; mv $OLD/server.key $OLD/k/mine.key; ln -s $OLD/k/mine.key $OLD/server.key
apply; [[ $RC == 0 && ! -L $NEW/server.crt && ! -L $NEW/server.key ]] && cmp -s "$K/ec.key" $NEW/server.key; check "links inside the old folder become files" $?
fresh; certbot ec; ln -s $L/fullchain.pem $OLD/a; ln -s $L/privkey.pem $OLD/b; link a b
apply; [[ $RC == 0 ]] && links_to $L/fullchain.pem $L/privkey.pem; check "link to a link inside: the outside target kept" $?

# ── Others could change the source ──
Q="chown root:root"
A=/etc/letsencrypt/archive
fresh; certbot ec; link $L/fullchain.pem $L/privkey.pem; chown nobody $A/ce/privkey1.pem
refused "link target of another user" "$Q $A/ce/privkey1.pem && chmod go-w $A/ce/privkey1.pem"
certbot ec; chmod g+w $A/ce/fullchain1.pem; refused "group-writable link target" "$Q $A/ce/fullchain1.pem "
certbot ec; chown nobody $A; refused "parent of the target of another user" "$Q $A "
certbot ec; chmod o+w /etc/letsencrypt/live; refused "parent of a link in between writable by others" "$Q /etc/letsencrypt/live "
fresh; mkdir /tmp/c; cp "$K"/ec.* /tmp/c; link /tmp/c/ec.crt /tmp/c/ec.key
refused "target in /tmp" "/tmp " "install -d"; [[ "$OUT" != *"chmod go-w /tmp"* ]]; check "without advice to close /tmp" $?
fresh; install -d /etc/clustereye/certs; cp "$K"/ec.* /etc/clustereye/certs; link ../certs/ec.crt ../certs/ec.key
refused "target elsewhere in /etc/clustereye" "install -d"; [[ "$OUT" != *"$Q /etc/clustereye "* ]]; check "without advice to take /etc/clustereye away" $?
! grep -E '(cp|install|mv) .*[^ ]* /etc/clustereye/[^ ]*$' <<< "$OUT"; check "no printed command writes below /etc/clustereye" $?
fix_copies() { grep -oE "(rm -f [^ ]+ && )?install -d .*" <<< "$OUT" > "$T/fix.sh"; run bash "$T/fix.sh"; }
fix_copies; apply
[[ $RC == 0 && "$(modes $NEW $NEW/server.crt $NEW/server.key)" == "root:root 755 root:root 600 root:root 600 " ]] && cmp -s "$K/ec.key" $NEW/server.key && conf_names $NEW/server.crt $NEW/server.key
check "and the printed commands fix it, with both files for root only" $?
fresh; migrate; chown nobody $OLD/server.key; migrate
[[ $RC == 1 ]] && { fix_copies; echo changed >> $OLD/server.crt; migrate; [[ $RC == 0 ]]; }; check "they also work over the leftover of a failed run" $?
fresh; d=$'/srv/a\e[31mb'; mkdir -p "$d"; cp "$K"/ec.* "$d"; chown nobody "$d"; link "$d/ec.crt" "$d/ec.key"; refused "directory name with an escape sequence" "/srv/a"
[[ "$OUT" != *$'\e'* ]]; check "printed without it" $?
fresh; sed -i "s#$OLD/server.crt#\"$d/ec.crt\"#; s#$OLD/server.key#\"$d/ec.key\"#" $CONF; migrate; [[ $RC == 0 && "$OUT" == *WARN*"/srv/a"* && "$OUT" != *$'\e'* ]]; check "also in the warning for a path outside" $?
fresh; link /nonexistent/a.crt /nonexistent/a.key; refused "dangling link" "/nonexistent" "does not exist"
fresh; ln -sfn server.crt $OLD/server.crt; refused "link to itself" "server.crt"
fresh; mv $OLD/server.key "$T/aside"; refused "missing key" "$OLD/server.key" "does not exist"
mkfifo $OLD/server.key; refused "FIFO" "$OLD/server.key"
fresh; mv $OLD $OLD.x; refused "no old folder" "$OLD"
fresh; chown nobody $OLD/server.crt $OLD/server.key; refused "files of another user: one command for both" "$Q $OLD/server.crt $OLD/server.key && chmod go-w $OLD/server.crt $OLD/server.key"
grep -oE 'chown root:root .*' <<< "$OUT" > "$T/fix.sh"; run bash "$T/fix.sh"; migrate; [[ $RC == 0 ]]; check "and that command fixes it" $?
fresh; chmod g+w $OLD/server.key; refused "group-writable key" "$Q $OLD/server.key "
fresh; chown clustereye $OLD; refused "old folder of clustereye" "$Q $OLD "

# ── clustereye swaps the folder ──
as_ce() { runuser -u clustereye -- "$@"; }
evil() {
  mkdir -p "$T/evil"; cp "$K/rsa.crt" "$T/evil/server.crt"; cp "$K/rsa.key" "$T/evil/server.key"; chmod -R a+rX "$T/evil"
}
evil
fresh; as_ce mv $OLD $OLD.x; as_ce cp -r "$T/evil" $OLD; refused "folder replaced by one of clustereye" "$OLD"
fresh; as_ce mv $OLD $OLD.x; as_ce ln -s "$T/evil" $OLD; refused "folder replaced by a link to a folder of root" "link"
fresh; as_ce mv $OLD $OLD.x; as_ce mkdir $OLD; as_ce ln -s "$T/evil/server.crt" "$T/evil/server.key" $OLD; refused "folder of clustereye with links to a pair of root" "$Q $OLD "
fresh; mkdir $OLD/k; ln -s "$T/evil/server.crt" $OLD/k/c; chown clustereye $OLD/k; link k/c "$T/evil/server.key"
refused "folder of clustereye inside the old folder" "$Q $OLD/k "
shim() { # <cmd> <body>: runs the body once, before the first real command
  printf '#!/bin/bash\nif [[ ! -e %s/swapped ]]; then\n%s\nfi\nexec /usr/bin/%s "$@"\n' "$T/tshim" "$2" "$1" > "$T/tshim/$1"; chmod 0755 "$T/tshim/$1"
}
SWAP="touch $T/tshim/swapped; (cd / && runuser -u clustereye -- mv $OLD $OLD.x && runuser -u clustereye -- cp -r $T/evil $OLD)"
for c in stat readlink cat; do
  fresh; shim "$c" "$SWAP"
  OUT="$(PATH="$T/tshim:$PATH" lib tls::migrate 2>&1)"; RC=$?
  [[ -e "$T/tshim/swapped" && "$(stat -c %U $OLD)" == clustereye ]] \
    && { { [[ $RC == 0 ]] && cmp -s "$T/tls.key" $NEW/server.key; } || [[ $RC == 1 && ! -e $NEW ]]; }
  check "folder swapped at the first $c: nothing of clustereye installed" $?
done

# ── The pair ──
fresh; cat "$K/rsa.key" > $OLD/server.key; refused "certificate and key of different types" "do not belong together"
fresh; cat "$K/ec.key" > $OLD/server.key; refused "certificate and key of the same type" "do not belong together"
fresh; echo garbage > $OLD/server.crt; refused "unreadable certificate" "server.crt"
fresh; echo garbage > $OLD/server.key; refused "unreadable key" "server.key"
fresh; cat "$K/rsa.crt" > $OLD/server.crt; cat "$K/enc.key" > $OLD/server.key
on_tty lib tls::migrate
[[ $RC == 0 && "$OUT" == *passphrase* && "$OUT" != *nter*"pass phrase"* ]] && cmp -s "$K/enc.key" $NEW/server.key; check "key with a passphrase: warns, never asks" $?

# ssl_password_file
nginx_t() { run setsid -w /usr/sbin/nginx -t; [[ $RC == 0 ]]; }
locked() { # <password file>: an encrypted pair, the password file named in clustereye.conf
  fresh; cat "$K/rsa.crt" > $OLD/server.crt; cat "$K/enc.key" > $OLD/server.key
  sed -i "s#^ *ssl_certificate_key.*#&\n    ssl_password_file $1;#" $CONF
}
quiet() { [[ "$OUT" != *secret* && "$OUT" != *nter*"pass phrase"* ]]; }
mkdir -p /etc/ssl/ce; (umask 077; printf 'wrong-one\nsecret\n' > /etc/ssl/ce/pass)
locked '"/etc/ssl/ce/pass"'; apply; a=$RC; quiet; b=$?
[[ $a == 0 && $b == 0 && "$OUT" != *WARN* ]] && grep -qx '    ssl_password_file   "/etc/ssl/ce/pass";' $CONF && nginx_t; check "ssl_password_file kept, nginx accepts the configuration" $?
apply; [[ $RC == 0 && "$(grep -c '^ *ssl_password_file' $CONF)" == 1 ]] && nginx_t; check "and kept by the next upgrade" $?
locked $OLD/pw; (umask 077; echo secret > $OLD/pw); apply; a=$RC; quiet; b=$?
[[ $a == 0 && $b == 0 && "$(modes $NEW/server.pass)" == "root:root 600 " ]] && cmp -s $OLD/pw $NEW/server.pass && grep -q "ssl_password_file *$NEW/server.pass;" $CONF && nginx_t
check "password file in the old folder moved" $?
run lib tls::remove_legacy; [[ $RC == 0 && ! -e $OLD && "$OUT" != *WARN* ]] && quiet && nginx_t; check "and the old folder goes away" $?
locked $OLD/pw; echo secret > $OLD/pw; chown nobody $OLD/pw; refused "password file of another user" "$Q $OLD/pw "; quiet; check "its content is not printed" $?
fix_copies; apply; [[ $RC == 0 && "$(modes $NEW/server.pass)" == "root:root 600 " ]] && grep -q "ssl_password_file *$NEW/server.pass;" $CONF && nginx_t; check "and the printed commands fix it" $?
locked $OLD/pw; refused "missing password file" "$OLD/pw does not exist"
locked $OLD/pw; echo secret > $OLD/pw; cat "$K/ec.crt" > $OLD/server.crt; refused "encrypted key of another certificate" "do not belong together"
fresh; cat "$K/rsa.crt" > $OLD/server.crt; cat "$K/enc.key" > $OLD/server.key
on_tty timeout 20 bash -c "$(declare -f lib); SRC=$SRC; CE_PORT=443 CE_HTTP_PORT=80 lib eval 'tls::migrate; nginx::refresh'"
[[ $RC != 0 && $RC != 124 && "$OUT" == *passphrase* ]] && ! grep 'pass phrase' <<< "$OUT" | grep -qv '\[ERR\]'  # a prompt would have no prefix
check "no password file anywhere: nginx -t fails instead of asking on the terminal" $?

# ── Paths outside the old folder ──
outside() { sed -i "s#$OLD/server.crt#$1#; s#$OLD/server.key#$2#" $CONF; }
mkdir -p /etc/ssl/ce; cp "$K"/ec.* /etc/ssl/ce
fresh; outside /etc/ssl/ce/ec.crt '"/etc/ssl/ce/ec.key"'; grep ssl_certificate $CONF > "$T/before"; apply
[[ $RC == 0 && ! -e $NEW && "$OUT" != *WARN* ]] && grep ssl_certificate $CONF | diff "$T/before" - ; check "directives outside the old folder kept as they are, nothing moved" $?
fresh; outside /etc/ssl/ce/ec.crt $OLD/server.key; cat "$K/ec.key" > $OLD/server.key; apply
[[ $RC == 0 && ! -e $NEW && "$OUT" == *WARN* ]] && conf_names /etc/ssl/ce/ec.crt $OLD/server.key; check "one path outside: both kept, with a warning" $?
run lib tls::remove_legacy; [[ $RC == 0 && "$OUT" == *WARN* && -e $OLD/server.key && ! -e /etc/clustereye/tls-MOVED.txt ]]; check "and the old folder stays while nginx uses it" $?
fresh; outside /etc/ssl/ce/ec.crt $OLD/server.key; refused "one path outside, wrong key" "do not belong together"
cp "$K"/rsa.* /etc/ssl/ce
pairs() { # <cert> <key>: a second pair in the HTTPS site
  sed -i "s#^ *ssl_certificate_key.*#&\n    ssl_certificate     $1;\n    ssl_certificate_key $2;#" $CONF
}
fresh; outside /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; pairs /etc/ssl/ce/rsa.crt /etc/ssl/ce/rsa.key
grep ssl_certificate $CONF > "$T/before"; apply
[[ $RC == 0 && "$OUT" != *WARN* ]] && grep ssl_certificate $CONF | diff "$T/before" - && nginx_t; check "two pairs outside: both kept, in order" $?
fresh; outside /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; pairs /etc/ssl/ce/rsa.crt /etc/ssl/ce/ec.key; refused "second pair does not match" "do not belong together" "rsa.crt"
fresh ec; pairs $OLD/server.crt $OLD/server.key; apply; [[ $RC == 0 && "$OUT" == *WARN*several* && "$(grep -c ssl_certificate_key $CONF)" == 1 ]]; check "several pairs in the old folder: the first one, with a warning" $?
fresh; outside /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; printf 'server {\n listen 8443 ssl; ssl_certificate /etc/ssl/ce/rsa.crt; ssl_certificate_key /etc/ssl/ce/rsa.key;\n}\n' >> $CONF; apply
[[ $RC == 0 && "$OUT" == *WARN*several* && "$(grep -c ssl_certificate_key $CONF)" == 1 ]] && conf_names /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; check "certificate of a second site not mixed in" $?
fresh; outside /etc/ssl/ce/none.crt /etc/ssl/ce/none.key; refused "missing file outside the old folder" "/etc/ssl/ce/none.crt"
fresh; sed -i "s|^ *ssl_certificate .*|    # ssl_certificate /etc/ssl/ce/ec.crt;\n&|" $CONF; apply; [[ $RC == 0 ]] && conf_names $NEW/server.crt $NEW/server.key; check "commented directive ignored" $?
fresh; run lib nginx::refresh; [[ $RC == 0 ]] && conf_names $OLD/server.crt $OLD/server.key; check "refresh without migrate keeps the paths" $?

# ── Leftover of a failed run, or files of the administrator ──
renew() { cat "$K/$1.crt" > $OLD/server.crt; cat "$K/$1.key" > $OLD/server.key; }
fresh; migrate; renew rsa; run lib eval 'tls::migrate; nginx::refresh; tls::remove_legacy'
[[ $RC == 0 && ! -e $OLD ]] && cmp -s "$K/rsa.crt" $NEW/server.crt && cmp -s "$K/rsa.key" $NEW/server.key; check "failed run, then a renewal in the old folder: the renewed pair is used" $?
D=$(compgen -G "$NEW.discard*"); [[ "$OUT" == *WARN*"$D"* && "$(modes "$D/server.key")" == "root:root 600 " ]] && cmp -s "$T/tls.key" "$D/server.key"; check "the replaced files differ: kept, with a warning" $?
[[ "$(ls -A $NEW | sort | tr '\n' ' ')" == "server.crt server.key " ]]; check "nothing else left in the new folder" $?
fresh; rm -rf $NEW.discard*; migrate; migrate; [[ $RC == 0 && "$OUT" != *WARN* && "$(ls -d $NEW*)" == "$NEW" ]]; check "the replaced files are the same: not kept" $?
fresh; migrate; cp -a $NEW $NEW.discard; echo mine > $NEW.discard/server.key; migrate; [[ $RC == 0 && "$(cat $NEW.discard*/server.key)" == mine ]]; check "left by a crash, with other files: kept" $?
rm -rf $NEW.discard*
fresh; migrate; renew rsa; mv $CONF "$CONF.broken.1"; migrate; [[ $RC == 0 ]] && cmp -s "$K/rsa.key" $NEW/server.key; check "also when the failed run put the configuration aside" $?
fresh; migrate; printf '#!/bin/bash\n/usr/bin/mv "$@" || exit\nkill -KILL $(ps -o ppid= -p $PPID) $PPID; sleep 5\n' > "$T/tshim/mv"; chmod 0755 "$T/tshim/mv"; renew rsa
PATH="$T/tshim:$PATH" lib tls::migrate >/dev/null 2>&1; unlink "$T/tshim/mv"
[[ ! -e $NEW || ( -s $NEW/server.crt && -s $NEW/server.key ) ]]; check "killed while the leftover is replaced: never half a pair" $?
apply; [[ $RC == 0 && ! -e $NEW.new ]] && cmp -s "$K/rsa.key" $NEW/server.key; check "and the next run finishes" $?
fresh; migrate; chown nobody $OLD/server.key; migrate; [[ $RC == 1 && -s $NEW/server.key && ! -e $NEW.new ]]; check "leftover, old files not usable: refused" $?
fresh; install -d $NEW; cp "$K/rsa.crt" $NEW/server.crt; cp "$K/rsa.key" $NEW/server.key; apply
[[ $RC == 0 && "$OUT" == *WARN*"$OLD"* ]] && cmp -s "$K/rsa.key" $NEW/server.key && conf_names $NEW/server.crt $NEW/server.key; check "files of the administrator used as they are" $?
fresh; apply; renew rsa; apply; [[ $RC == 0 ]] && cmp -s "$T/tls.key" $NEW/server.key; check "killed after the refresh: the configuration names the new folder, left alone" $?
run lib tls::remove_legacy; [[ $RC == 0 && "$(ls -A $NEW | wc -l)" == 2 ]]; check "and the marker goes" $?

# ── New folder already filled ──
fresh; apply; run lib tls::remove_legacy
[[ $RC == 0 && "$OUT" != *WARN* && ! -e $OLD && "$(ls /etc/clustereye)" != *tls.old* ]] && grep -q "$NEW" /etc/clustereye/tls-MOVED.txt \
  && [[ "$(stat -c %U /etc/clustereye/tls-MOVED.txt)" == clustereye ]]
check "remove_legacy leaves only the note with the new path" $?
! cp "$K/rsa.crt" $OLD/server.crt 2>/dev/null; check "a script copying to the old path fails" $?
run lib tls::remove_legacy; [[ $RC == 0 && -z "$OUT" ]]; check "remove_legacy does nothing the second time" $?
install -d $OLD; cp "$K/rsa.crt" $OLD/server.crt; cp "$K/rsa.key" $OLD/server.key; apply
[[ $RC == 0 && "$OUT" == *WARN*"$OLD"* ]] && cmp -s "$T/tls.key" $NEW/server.key; check "old folder reappears: new one left alone, with a warning" $?
run lib tls::remove_legacy
[[ $RC == 0 && ! -e $OLD && "$OUT" == *WARN* ]] && cmp -s "$K/rsa.key" /etc/clustereye/tls.old-*/server.key; check "files that exist nowhere else are put aside, not deleted" $?
cat "$K/rsa.key" > $NEW/server.key; migrate; [[ $RC == 1 && "$OUT" == *"do not belong together"* ]]; check "wrong pair in the new folder refused" $?
fresh; install -d $NEW; cp "$K/ec.crt" $NEW/server.crt; migrate; [[ $RC == 1 && "$OUT" == *"$NEW"* ]] && cmp -s "$K/ec.crt" $NEW/server.crt; check "half-filled new folder refused, untouched" $?
fresh; apply; printf 'server { listen 8443 ssl; ssl_certificate %s/server.crt; ssl_certificate_key %s/server.key; }\n' $OLD $OLD > /etc/nginx/conf.d/other.conf
run lib tls::remove_legacy; rm -f /etc/nginx/conf.d/other.conf; [[ $RC == 0 && "$OUT" == *WARN* && -e $OLD/server.key ]]; check "old folder stays while another site uses it" $?
run lib eval 'write_as_clustereye() { return 1; }; tls::remove_legacy'; [[ $RC == 0 && "$OUT" == *WARN* && "$OUT" != *"Command failed"* ]]; check "a note that cannot be written does not fail the upgrade" $?
fresh; apply; as_ce mv $OLD $OLD.x; as_ce ln -s /etc/ssl/ce $OLD; run lib tls::remove_legacy
[[ $RC == 0 && ! -e $OLD && ! -L $OLD && -e /etc/ssl/ce/ec.key ]]; check "old folder replaced by a link: its target is untouched" $?
fresh; apply; as_ce mv $OLD $OLD.x; as_ce ln -s $NEW $OLD; run lib tls::remove_legacy
[[ $RC == 0 && -s $NEW/server.crt && -s $NEW/server.key && ! -L $OLD ]]; check "old folder replaced by a link to the new one: the certificate stays" $?
fresh; apply; ln -s $OLD/server.key /etc/ssl/ce/linked.key; printf 'server { listen 8443 ssl; ssl_certificate %s/server.crt; ssl_certificate_key /etc/ssl/ce/linked.key; }\n' $NEW > /etc/nginx/conf.d/other.conf
run lib tls::remove_legacy; rm -f /etc/nginx/conf.d/other.conf; [[ $RC == 0 && "$OUT" == *WARN* && -e $OLD/server.key ]]; check "old folder stays while another site reaches it through a link" $?
fresh; apply; echo secret > $OLD/pw; ln -sfn $OLD/pw /etc/ssl/ce/linked.pw; printf 'server { listen 8443 ssl; ssl_certificate /etc/ssl/ce/ec.crt; ssl_certificate_key /etc/ssl/ce/ec.key; ssl_password_file /etc/ssl/ce/linked.pw; }\n' > /etc/nginx/conf.d/other.conf
run lib tls::remove_legacy; rm -f /etc/nginx/conf.d/other.conf; [[ $RC == 0 && "$OUT" == *WARN* && -e $OLD/pw ]]; check "also when only its password file is a link into it" $?

fresh; apply; ln -s /etc/clustereye/tls/server.crt /etc/ssl/ce/ca.pem; printf 'server { listen 8443; location / { proxy_pass https://127.0.0.1:1; proxy_ssl_trusted_certificate /etc/ssl/ce/ca.pem; } }\n' > /etc/nginx/conf.d/other.conf
run lib tls::remove_legacy; /usr/sbin/nginx -t 2> /dev/null; ok=$?; rm -f /etc/nginx/conf.d/other.conf /etc/ssl/ce/ca.pem; [[ $RC == 0 && $ok == 0 && "$OUT" == *"nginx still uses files in"* && -e $OLD/server.crt ]]; check "and when another kind of certificate is a link into it" $?
fresh; apply; echo 'bogus on;' > /etc/nginx/conf.d/other.conf; run lib tls::remove_legacy; rm -f /etc/nginx/conf.d/other.conf
[[ $RC == 0 && -e $OLD/server.crt && "$OUT" == *"not known"* && "$OUT" != *"still uses files"* ]]; check "nginx -T fails: the folder stays, and the output does not claim that nginx uses it" $?

# ── Directives that the parser cannot read ──
unreadable() { # <name> <sed script for clustereye.conf>
  fresh; sed -i "$2" $CONF; cp $CONF "$T/conf"; nginx_t || check "$1: valid for nginx" 1
  refused "$1" "$CONF" "ssl_certificate" "directly"; cmp -s "$T/conf" $CONF || check "$1: configuration untouched" 1
}
printf 'ssl_certificate /etc/ssl/ce/ec.crt;\nssl_certificate_key /etc/ssl/ce/ec.key;\n' > /etc/ssl/ce/tls.inc
cp "$K/ec.crt" '/etc/ssl/ce/a;b.crt'; cp "$K/ec.crt" '/etc/ssl/ce/a{b.crt'; cp "$K/ec.crt" '/etc/ssl/ce/a b.crt'; cp "$K/ec.crt" '/etc/ssl/ce/a\ b.crt'
unreadable "certificate in an included file" 's#^ *ssl_certificate .*#include /etc/ssl/ce/tls.inc;#; /^ *ssl_certificate_key/d'
fresh; sed -i 's#^ *ssl_certificate .*#ssl_certificate\n/etc/ssl/ce/ec.crt;#; s#^ *ssl_certificate_key .*#ssl_certificate_key\n/etc/ssl/ce/ec.key;#' $CONF
migrate; [[ $RC == 0 && "$OUT" == *"keeps its certificate: /etc/ssl/ce/ec.crt"* ]]; check "values on the next line are read" $?
fresh; sed -i "s#^ *ssl_certificate_key .*#ssl_certificate_key\\n$OLD/server.key;#" $CONF; migrate; [[ $RC == 0 && "$OUT" == *"moved to $NEW"* ]]; check "only the key on the next line: read as well" $?
unreadable '";" inside quotes' 's#^ *ssl_certificate .*#ssl_certificate "/etc/ssl/ce/a;b.crt";#; s#^ *ssl_certificate_key .*#ssl_certificate_key /etc/ssl/ce/ec.key;#'
unreadable '"{" inside quotes' "s#^ *ssl_certificate .*#ssl_certificate '/etc/ssl/ce/a{b.crt';#; s#^ *ssl_certificate_key .*#ssl_certificate_key /etc/ssl/ce/ec.key;#"
unreadable "backslash" 's#^ *ssl_certificate .*#ssl_certificate /etc/ssl/ce/a\\ b.crt;#; s#^ *ssl_certificate_key .*#ssl_certificate_key /etc/ssl/ce/ec.key;#'
fresh; outside '"/etc/ssl/ce/a b.crt"' /etc/ssl/ce/ec.key; apply; [[ $RC == 0 ]] && grep -qF 'ssl_certificate     "/etc/ssl/ce/a b.crt";' $CONF; check "a space inside quotes is fine" $?

# ── install.sh ──
wipe() { fresh; rm -rf /etc/clustereye/tls /etc/nginx/clustereye /etc/nginx/conf.d/clustereye.conf; }
setup() { run lib eval 'dirs::ensure; tls::setup; nginx::_render_conf; dirs::verify'; }
wipe; CE_DOMAIN=ce.example.com setup
[[ $RC == 0 && ! -e $OLD && "$(modes $NEW $NEW/server.crt $NEW/server.key)" == "root:root 755 root:root 644 root:root 600 " ]] && conf_names $NEW/server.crt $NEW/server.key
check "fresh self-signed install uses the new folder" $?
cp $NEW/server.key "$T/first"; setup; [[ $RC == 0 ]] && cmp -s "$T/first" $NEW/server.key; check "installing again keeps the certificate" $?
export CE_TLS=provided CE_TLS_CERT="$K/rsa.crt" CE_TLS_KEY="$K/rsa.key"
wipe; setup; [[ $RC == 0 && ! -e $OLD && "$(modes $NEW/server.crt $NEW/server.key)" == "root:root 644 root:root 600 " ]] && cmp -s "$K/rsa.key" $NEW/server.key && conf_names $NEW/server.crt $NEW/server.key
check "--tls=provided uses the new folder" $?
fresh; outside /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; setup; [[ $RC == 0 ]] && conf_names $NEW/server.crt $NEW/server.key; check "--tls=provided replaces paths outside" $?
CE_TLS_KEY="$K/ec.key"; wipe; setup; [[ $RC == 1 && "$OUT" == *"do not belong together"* && ! -e $NEW/server.key ]]; check "--tls=provided with a wrong key refused" $?
unset CE_TLS CE_TLS_CERT CE_TLS_KEY
fresh rsa; setup; [[ $RC == 0 ]] && cmp -s "$K/rsa.key" $NEW/server.key; check "installing over an old server keeps its certificate" $?
fresh; outside /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; setup; [[ $RC == 0 ]] && conf_names /etc/ssl/ce/ec.crt /etc/ssl/ce/ec.key; check "and a certificate outside" $?
fresh; mv $OLD/server.crt $OLD/server.key "$T/"; setup; [[ $RC == 0 && -s $NEW/server.key ]]; check "old server without its files gets a new certificate" $?
run grep -rn '/etc/clustereye/tls' "$SRC" --include='*.sh' --include='*.conf' --include='*.inc'
[[ -n "$OUT" ]] && ! grep -qv '/lib/tls.sh:' <<< "$OUT"; check "only tls.sh knows the old path" $?
finish
