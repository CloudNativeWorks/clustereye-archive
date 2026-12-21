#!/usr/bin/env bash
# nginx includes live in the root-owned /etc/nginx/clustereye.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
export CE_PORT=443 CE_HTTP_PORT=80

# The owner of /etc/clustereye aims the old include at a root file.
echo precious > /root/target
runuser -u clustereye -- ln -sf /root/target /etc/clustereye/nginx-security-headers.inc
run lib eval 'tls::migrate; nginx::refresh'
[[ $RC == 0 && "$(cat /root/target)" == precious ]]; check "refresh does not write through /etc/clustereye" $?
[[ "$(stat -c '%U:%G %a' /etc/nginx/clustereye)" == "root:root 755" \
   && "$(stat -c '%U:%G %a' /etc/nginx/clustereye/*.inc)" == $'root:root 644\nroot:root 644' ]]
check "includes are root-owned in /etc/nginx/clustereye" $?
/usr/sbin/nginx -T > "$T/nginx-T" 2>/dev/null
! grep -E '^\s*(include|ssl_certificate|ssl_certificate_key)\s+/etc/clustereye' "$T/nginx-T" && grep -q '^# configuration file /etc/nginx/clustereye/nginx-security-headers.inc' "$T/nginx-T"
check "the loaded configuration includes nothing from /etc/clustereye" $?
[[ -e /etc/clustereye/nginx-locations.inc ]]; check "refresh alone keeps the old includes (a restore needs them)" $?
run served_ui; [[ "$OUT" == *1.6.90* ]]; check "nginx serves the UI with the new includes" $?

# A site of the administrator's that uses them: without them nginx would not start.
other=/etc/nginx/conf.d/other.conf
for inc in /etc/clustereye/nginx-locations.inc '/etc/clustereye/nginx-*.inc' /etc/nginx/ce-link.inc; do
  rm -f /etc/clustereye/nginx-security-headers.inc; echo '# mine' > /etc/clustereye/nginx-security-headers.inc
  ln -sfn /etc/clustereye/nginx-locations.inc /etc/nginx/ce-link.inc
  echo "server { listen 8444; include $inc; }" > $other; run lib nginx::remove_legacy_includes; /usr/sbin/nginx -t 2> /dev/null; ok=$?
  [[ $RC == 0 && $ok == 0 && -e /etc/clustereye/nginx-locations.inc && -e /etc/clustereye/nginx-security-headers.inc && "$OUT" == *WARN*"nginx still uses"* ]] && ! compgen -G '/var/lib/clustereye-upgrade/nginx-includes-*' > /dev/null; check "another site includes $inc: both stay, with a warning" $?
done
echo 'bogus on;' > $other; run lib nginx::remove_legacy_includes; [[ $RC == 0 && -e /etc/clustereye/nginx-locations.inc && "$OUT" == *WARN*"not known"* ]]; check "nginx -T fails: they stay as well" $?
rm -f $other /etc/nginx/ce-link.inc /etc/clustereye/nginx-security-headers.inc; runuser -u clustereye -- ln -sf /root/target /etc/clustereye/nginx-security-headers.inc

run lib nginx::remove_legacy_includes
[[ $RC == 0 ]] && ! compgen -G '/etc/clustereye/nginx-*.inc' >/dev/null && [[ "$(cat /root/target)" == precious ]]
check "remove_legacy_includes removes the old files, not a link's target" $?
run lib nginx::remove_legacy_includes; [[ $RC == 0 && -z "$OUT" ]]; check "and does nothing the second time" $?
runuser -u clustereye -- mkdir -p /etc/clustereye/nginx-locations.inc/x
run lib nginx::remove_legacy_includes; [[ $RC == 0 && "$OUT" != *"Command failed"* ]]; check "an odd leftover does not fail the upgrade" $?
! grep -rn '/etc/clustereye/nginx-' "$REPO/deploy/standalone/templates"; check "no template names the old include paths" $?

install_old 1.6.81 1.6.90
cp /etc/nginx/conf.d/clustereye.conf "$T/conf"; echo 'bogus on;' >> "$SRC/templates/nginx.conf"
run lib nginx::refresh
[[ $RC == 1 && "$OUT" == *bogus* ]] && cmp -s "$T/conf" /etc/nginx/conf.d/clustereye.conf && compgen -G '/etc/nginx/conf.d/clustereye.conf.broken.*' >/dev/null
check "invalid configuration: the one before is back, the broken one is kept aside" $?
printf 'bogus\033[31m on;\n' >> "$SRC/templates/nginx.conf"; sed -i '/^bogus on;/d' "$SRC/templates/nginx.conf"
run lib nginx::refresh; [[ $RC == 1 && "$OUT" == *'[31m'* && "$OUT" != *$'\033'* ]]; check "no control characters of a configuration on the terminal" $?
cp "$T/conf" /etc/nginx/conf.d/clustereye.conf; printf 'bogus\033[31m on;\n' >> /etc/nginx/conf.d/clustereye.conf
run lib nginx::check_running; [[ $RC == 1 && "$OUT" == *'[31m'* && "$OUT" != *$'\033'* ]]; check "also in the check before an upgrade" $?
cp "$T/conf" /etc/nginx/conf.d/clustereye.conf; cp "$REPO/deploy/standalone/templates/nginx.conf" "$SRC/templates/nginx.conf"

# The includes of an old server belong to clustereye: a FIFO there blocks nginx.
rm -f /etc/clustereye/nginx-locations.inc; runuser -u clustereye -- mkfifo /etc/clustereye/nginx-locations.inc; SECONDS=0
(sleep 25; while :; do pkill -KILL -f 'nginx -t'; sleep 1; done) > /dev/null 2>&1 & watchdog=$!
CE_NGINX_TEST_LIMIT=2 run lib nginx::check_running; kill $watchdog
[[ $RC == 1 && $SECONDS -lt 30 && "$OUT" == *"did not end"* ]] && ! pgrep -f 'nginx -t' >/dev/null; check "nginx -t that never ends: a time limit" $?
rm /etc/clustereye/nginx-locations.inc; cp "$SRC/templates/nginx-locations.inc" /etc/clustereye/nginx-locations.inc

# ── [::] listeners: an upgrade adds none ──
rendered() { # <sed script for the installed configuration> [function to call first]
  sed "$1" "$T/conf" > /etc/nginx/conf.d/clustereye.conf
  run lib eval "nginx::_ipv6_available() { true; }; ${2:-nginx::detect_listen}; tls::migrate >/dev/null; nginx::_compose_conf $T/new \$CE_SCRIPT_DIR/templates/nginx.conf \$CE_SCRIPT_DIR/templates/nginx-http-block.conf; grep -oE '^ *listen .*;' $T/new | sed 's/^ *//'"
  cp "$T/conf" /etc/nginx/conf.d/clustereye.conf
}
unset CE_PORT CE_HTTP_PORT
rendered ''; [[ "$OUT" == $'listen 443 ssl http2;\nlisten 80 http2;' ]]; check "none before: none added" $?
rendered 's/listen 443 ssl http2;/&\n listen [::]:443 ssl http2;/'; [[ "$OUT" == $'listen 443 ssl http2;\nlisten [::]:443 ssl http2;\nlisten 80 http2;' ]]; check "only for HTTPS: kept there, not added for HTTP" $?
rendered 's/listen 80 http2;/&\n listen [::]:80 http2;/'; [[ "$OUT" == $'listen 443 ssl http2;\nlisten 80 http2;\nlisten [::]:80 http2;' ]]; check "only for HTTP: the same" $?
rendered 's/listen 443 ssl/listen [::]:443 ssl/'; [[ "$OUT" == $'listen [::]:443 ssl http2;\nlisten 80 http2;' ]]; check "only IPv6: no IPv4 listener added" $?
rendered '' 'CE_PORT=443 CE_HTTP_PORT=80'; [[ "$OUT" == $'listen 443 ssl http2;\nlisten [::]:443 ssl http2;\nlisten 80 http2;\nlisten [::]:80 http2;' ]]; check "install.sh adds both, as before" $?
# ── Server names ──
C=/etc/nginx/conf.d/clustereye.conf
install_old 1.6.81 1.6.90; cp $C "$T/conf"
names() { # <names for HTTPS> <names for HTTP>: a refresh with them; prints what is written then
  A="$1" B="$2" awk '/^    server_name _;/ { n++; $0 = n == 1 ? ENVIRON["A"] : ENVIRON["B"] } { print }' "$T/conf" > $C
  run lib eval 'nginx::detect_listen; nginx::detect_names; tls::migrate > /dev/null; nginx::prepare; nginx::refresh; verify::nginx_loaded "$CE_NGINX_ID" && [[ "$(nginx::sum "$NGINX_CONF")" == "$NGINX_SUM" ]] && echo loaded'
  NAMES=$(grep -oE '^ *server_name .*' $C | sed 's/^ *//')
}
export CE_VERIFY_NGINX=5
names '    server_name _;' '    server_name _;'; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == $'server_name _;\nserver_name _;' ]]; check "server names: none of their own" $?
# Another site is the default one, as in production: only the name leads to ours.
echo 'server { listen 443 ssl default_server; listen 80 default_server http2; ssl_certificate /run/ce-test/tls.crt; ssl_certificate_key /run/ce-test/tls.key; return 404; }' > /etc/nginx/conf.d/aaa.conf
names '    server_name ce.example.com ce;' '    server_name plain.example.com;'; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == $'server_name ce.example.com ce;\nserver_name plain.example.com;' ]]; check "server names are kept, each in its block, and ours is found beside a default site" $?
names $'    server_name ce.example.com   # main\n       www.example.com;\n    server_name third.example.com;' ''; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == $'server_name ce.example.com www.example.com third.example.com;\nserver_name _;' ]]; check "on several lines, with a comment, and a block without a name" $?
names '    server_name *.example.com;' '    server_name .example.com;'; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == *"*.example.com;"*" .example.com;" ]]; check "wildcards" $?
names '    server_name ~^ce\d+\.example\.net$;' '    server_name $hostname;'; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == $'server_name ~^ce\\d+\\.example\\.net$ _;\nserver_name $hostname _;' ]]; check "a regular expression: kept, with a name that the check can ask for" $?
names '    server_name ce.example.com "~^b\d{2}\.ex$";' '    server_name "~^ce\d{2}\.example\.net$";'; [[ $RC == 0 && "$OUT" == *loaded* && "$OUT" != *WARN* && "$NAMES" == $'server_name ce.example.com "~^b\\d{2}\\.ex$";\nserver_name "~^ce\\d{2}\\.example\\.net$" _;' ]]; check "with braces, beside a plain name and alone: all kept" $?
names '    server_name "~^a\d{2}\.ex$"; server_name "~^b\d{2}\.ex$"; server_name '"'~^c;#{\\'}'"';' '    server_name "ce.example.com";'; [[ $RC == 0 && "$OUT" == *loaded* && "$NAMES" == $'server_name "~^a\\d{2}\\.ex$" "~^b\\d{2}\\.ex$" \'~^c;#{\\\'}\' _;\nserver_name "ce.example.com";' ]]; check "several directives with braces, quotes and comment signs: nginx accepts the result" $?
names '    server_name ce.example.com "~^a b$";' ''; [[ $RC == 0 && "$OUT" == *loaded* && "$OUT" != *WARN* && "$NAMES" == $'server_name ce.example.com "~^a b$";\nserver_name _;' ]]; check "a space in quotes: kept" $?

# Other layouts. Asks for the names as a customer does, beside that default site.
tls_dir='ssl_certificate /etc/clustereye/tls/server.crt; ssl_certificate_key /etc/clustereye/tls/server.key;'
layout() { # <awk program for the old configuration>
  local aaa=0; mv /etc/nginx/conf.d/aaa.conf "$T/aaa" 2> /dev/null && aaa=1
  install_old 1.6.81 1.6.90; [[ $aaa == 0 ]] || mv "$T/aaa" /etc/nginx/conf.d/aaa.conf
  awk "$1" "$T/conf" > $C; /usr/sbin/nginx -t || cat $C; systemctl reload nginx; sleep 1
  run bash /root/pkg-names/upgrade.sh --no-backup; NAMES=$(grep -oE '^ *server_name .*' $C | sed 's/^ *//')
}
make_package /root/pkg-names 1.6.82 1.6.91
at() { [[ "$(/usr/bin/curl -sk --http2-prior-knowledge --connect-to "::127.0.0.1:" "$1/version.json")" == *'"1.6.91"'* ]]; } # <scheme://name>: ClusterEye is there
unkept() { grep -F WARN <<< "$OUT" | grep -qF -- " $1 "; }
two='/^server/ { n++ }'
redirect() { echo "server { listen $1; server_name $2; ${3:-} return 301 https://ce.example.com\$request_uri; }"; }
layout "$two"' n == 1 && /^server/ { print "'"$(redirect '443 ssl http2' 'old.example.com ~^o\\d+$' "$tls_dir")"'" } /server_name _/ { sub("_;", n == 1 ? "ce.example.com;" : "plain.example.com;") } { print }'
[[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name plain.example.com;' ]] && at https://ce.example.com && at http://plain.example.com; check "a redirect block before ours, both with TLS: our name is kept" $?
unkept old.example.com && unkept '~^o\d+$' && ! unkept ce.example.com; check "and a warning names each of the other block" $?
layout "$two"' n == 2 { next } /listen 443/ { print; print "    listen 80 http2;"; next } /server_name _/ { sub("_;", "ce.example.com ce2.example.com;") } { print }'
[[ $RC == 0 && "$OUT" != *"not kept"* && "$NAMES" == $'server_name ce.example.com ce2.example.com;\nserver_name ce.example.com ce2.example.com;' ]] && at https://ce.example.com && at http://ce.example.com && at http://ce2.example.com; check "one block for both ports: its names count for both" $?
layout "$two"' n == 2 { next } n == 1 && /^server/ { print "'"$(redirect 80 ce.example.com)"'" } /server_name _/ { sub("_;", "ce.example.com;") } { print }'
[[ $RC == 0 && "$OUT" != *"not kept"* && "$NAMES" == $'server_name ce.example.com;\nserver_name ce.example.com;' ]] && at https://ce.example.com && at http://ce.example.com; check "a redirect block for port 80 with the same name" $?
layout "$two"' /server_name _/ { sub("_;", n == 1 ? "a.example.com \"~^b\\d{2}\\.ex$\"; server_name c.example.com a.example.com;" : "a.example.com;") } { print }'
[[ $RC == 0 && "$NAMES" == $'server_name a.example.com "~^b\\d{2}\\.ex$" c.example.com;\nserver_name a.example.com;' ]] && at https://a.example.com && at https://b12.ex && at https://c.example.com; check "several directives, a regular expression with braces: all are kept and work" $?
layout "$two"' /server_name _/ && n == 1 { sub("_;", "\"~^a\\d{2}\\.ex$\"; server_name \"~^b\\d{2}\\.ex$\";") } { print }'
[[ $RC == 0 && "$OUT" == *"Upgrade complete"* && "$OUT" != *"not kept"* ]] && at https://a12.ex && at https://b12.ex; check "two directives with braces: a healthy upgrade ends well" $?
layout "$two"' n == 1 && /^server/ { print "'"$(redirect '443 ssl http2' old.example.com "$tls_dir")"'" } /server_name _/ { sub("_;", "ce.example.com;") } /include .*nginx-locations.inc/ && n == 1 { print "location / { root /usr/share/clustereye/web; }  location /api { proxy_pass http://api_backend; }"; next } { print }'
[[ $RC == 0 ]] && at https://ce.example.com && unkept old.example.com; check "our block has its own locations instead of the include" $?
layout "$two"' n == 1 && /^server/ && !done { done = 1 } /server_name _/ { sub("_;", n == 1 ? "ce.example.com;" : "_;") } { line[NR] = $0; b[NR] = n } END { for (i = 1; i <= NR; i++) if (b[i] < 2) print line[i]; for (i = 1; i <= NR; i++) if (b[i] == 1) { sub("ce.example.com", "second.example.com", line[i]); print line[i] }; for (i = 1; i <= NR; i++) if (b[i] == 2) print line[i] }'
[[ $RC == 0 ]] && at https://ce.example.com && at https://second.example.com; check "two blocks with our include: the names of both" $?
# Sites of others in the same file. Only ours gives ports, certificate and names.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=foreign -keyout /etc/ssl/foreign.key -out /etc/ssl/foreign.crt 2> /dev/null
listening() { L=$(grep -oE '^ *listen .*;' $C | sed 's/^ *//'); OUT+=$'\n'"$L"; [[ "$L" == "$1" ]]; }
our_cert() { [[ "$(grep -oE '^ *ssl_certificate .*;' $C | sed 's/^ *//')" == 'ssl_certificate     /etc/nginx/clustereye/tls/server.crt;' && "$(openssl s_client -connect "127.0.0.1:443" -servername ce.example.com < /dev/null 2> /dev/null | openssl x509 -noout -subject)" == *test* ]]; }
foreign_tls='server { listen 9443 ssl http2; server_name intranet.ex; ssl_certificate /etc/ssl/foreign.crt; ssl_certificate_key /etc/ssl/foreign.key; root /srv; }'
named='/server_name _/ { sub("_;", n == 1 ? "ce.example.com;" : "plain.example.com;") }'
layout "$two"' n == 1 && /^server/ { print "'"$foreign_tls"'" } '"$named"' { print }'
[[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name plain.example.com;' ]] && listening $'listen 443 ssl http2;\nlisten 80 http2;' && our_cert && at https://ce.example.com && at http://plain.example.com; check "another site with TLS before ours: our port, certificate and names" $?
unkept intranet.ex && grep WARN <<< "$OUT" | grep -q 9443; check "and warnings name the other site and its port" $?
layout "$two"' n == 1 && /^server/ { print "'"$foreign_tls"'" } '"$named"' { gsub("/etc/clustereye/nginx-locations.inc", "\"/etc/clustereye/nginx-loc*.inc\""); print }'
[[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name plain.example.com;' ]] && listening $'listen 443 ssl http2;\nlisten 80 http2;' && our_cert && at https://ce.example.com; check "the same, and ours includes our file with a wildcard" $?
layout "$two"' n == 1 && /^server/ { print "'"$(redirect 80 ce.example.com)"'" } /listen 80/ { sub("80", "8090") } '"$named"' { print }'
[[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name plain.example.com;' ]] && listening $'listen 443 ssl http2;\nlisten 8090 http2;' && at https://ce.example.com && grep WARN <<< "$OUT" | grep -q '80'; check "a redirect on 80 before our own block on 8090: 8090 stays ours, and a warning names 80" $?
for code in 301 '302 https://other.example.com' ; do
  layout "$two"' n == 2 { next } n == 1 && /^server/ { print "server { listen 80; server_name r.example.com; location /.well-known/acme-challenge/ { root /srv; } location / { return '"$code"'; } }" } '"$named"' { print }'
  [[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name r.example.com;' ]] && listening $'listen 443 ssl http2;\nlisten 80 http2;' && at https://ce.example.com && at http://r.example.com; check "a redirect in a location, with one for certificates beside it ($code): is our port without TLS" $?
done
layout "$two"' n == 2 { next } n == 1 && /^server/ { print "server { listen 80; server_name intranet.ex; root /srv; location /old { return 301 /new; } }" } '"$named"' { print }'
[[ $RC == 0 && "$NAMES" == 'server_name ce.example.com;' ]] && listening 'listen 443 ssl http2;' && at https://ce.example.com && unkept intranet.ex; check "another site without TLS, no redirect: not taken over, and a warning names it" $?
layout "$two"' n == 1 && /^server/ { print "server { listen 80; server_name intranet.ex; root /srv; }" } '"$named"' { print }'
[[ $RC == 0 && "$NAMES" == $'server_name ce.example.com;\nserver_name plain.example.com;' ]] && listening $'listen 443 ssl http2;\nlisten 80 http2;' && unkept intranet.ex; check "the same beside our own block without TLS" $?
# A certificate above the first block.
layout "$two"' NR == 1 { print "ssl_certificate /etc/clustereye/tls/server.crt; ssl_certificate_key /etc/clustereye/tls/server.key;" } /^ *ssl_certificate/ { next } '"$named"' { print }'
[[ $RC == 0 ]] && our_cert && at https://ce.example.com; check "the certificate is above the first server block" $?
rm /etc/nginx/conf.d/aaa.conf
# One address written in two ways, in two of our blocks.
layout "$two"' /server_name _/ { sub("_;", n == 1 ? "ce.example.com;" : "plain.example.com;") } /listen 80/ { sub("80 http2", "80 default_server http2") } { line[NR] = $0; b[NR] = n; print } END { for (i = 1; i <= NR; i++) if (b[i] == 2) { sub("80 default_server http2", "0.0.0.0:80 http2", line[i]); sub("plain", "plain2", line[i]); print line[i] } }'
[[ $RC == 0 && "$(grep -c '^ *listen .*80' $C)" == 1 ]] && at http://plain.example.com && at http://plain2.example.com; check "80 default_server and 0.0.0.0:80 in two of our blocks: one address" $?
install_old 1.6.81 1.6.90; awk "$two"' n == 1 { next } n == 2 && /^server/ { print "'"$foreign_tls"'" } { print }' "$T/conf" > $C; /usr/sbin/nginx -t 2> /dev/null; ok=$?; cp $C "$T/now"; run bash /root/pkg-names/upgrade.sh --no-backup
[[ $ok == 0 && $RC == 1 && "$OUT" == *"No HTTPS port was found for ClusterEye"* ]] && cmp -s $C "$T/now"; check "only another site has TLS: refused, its port and certificate are not taken" $?
install_old 1.6.81 1.6.90; run bash /root/pkg-names/upgrade.sh --no-backup
[[ $RC == 0 && "$(grep WARN <<< "$OUT" | grep -c 'not kept')" == 0 ]] && listening $'listen 443 ssl http2;\nlisten 80 http2;' && our_cert; check "an ordinary file: nothing is different" $?
install_old 1.6.81 1.6.90; echo 'server { listen 8444; include /etc/clustereye/nginx-loc*.inc; }' > $other; systemctl reload nginx; run bash /root/pkg-names/upgrade.sh --no-backup
/usr/sbin/nginx -t 2> /dev/null; ok=$?; rm -f $other; [[ $RC == 0 && $ok == 0 && -e /etc/clustereye/nginx-locations.inc && -e /etc/clustereye/nginx-security-headers.inc && "$OUT" == *"nginx still uses"* && "$OUT" == *"Upgrade complete"* ]]; check "a whole upgrade beside a site that uses the old includes: nginx can start again" $?

# ── The progress of an upgrade ──
install_old 1.6.81 1.6.90; run bash /root/pkg-names/upgrade.sh --no-backup; [[ $RC == 0 ]] || check "upgrade before the next tests" 1
ID=0123456789abcdef0123456789abcdef; CE_RUN_ID=$ID lib progress::set schema; S=/usr/share/clustereye
systemctl stop clustereye-api
for base in https://127.0.0.1 "--http2-prior-knowledge http://127.0.0.1"; do
  run /usr/bin/curl -ski $base/upgrade-status/$ID.json
  [[ "$(head -n 1 <<< "$OUT")" == *" 200"* && "$OUT" == *'{"format":1,"phase":"schema","exit_code":null,'* && "$(grep -i '^cache-control' <<< "$OUT" | tr -d '\r')" == [Cc]ache-[Cc]ontrol:\ no-store ]] \
    && grep -qi '^content-type: application/json' <<< "$OUT" && grep -qi '^x-content-type-options: nosniff' <<< "$OUT"; check "${base##* }: served without the API, not to be stored" $?
done
run /usr/bin/curl -sk -H 'CEFE: Yes' https://127.0.0.1/upgrade-status/$ID.json; [[ "$OUT" == *'"phase":"schema"'* ]]; check "also with the header of the UI's calls" $?
code() { /usr/bin/curl -sk --path-as-is -o "$T/body" -w '%{http_code}' "https://127.0.0.1$1"; }
echo private > $S/upgrade-status/notes.json; echo private > $S/upgrade-status/$ID.json.tmp; echo private > $S/private.json; mkdir $S/upgrade-status/${ID//0/1}.json
bad=0 OUT=""; for u in "" notes.json $ID.json.tmp $ID.json/ $ID ${ID^^}.json ${ID}0.json ${ID//0/1}.json ${ID//0/2}.json x/$ID.json; do c=$(code "/upgrade-status/$u"); OUT+="$c $u"$'\n'; [[ $c == 404 ]] && ! grep -q private "$T/body" || bad=1; done; check "everything else there: 404" $bad
# nginx resolves ".." first, so this is /config.js, which everybody may read.
c=$(code /upgrade-status/../config.js); OUT="$c"; [[ $c == 200 ]] && cmp -s "$T/body" $S/web/config.js; check "/upgrade-status/../config.js is the public /config.js" $?
bad=0 OUT=""; for u in ../private.json ..%2fprivate.json %2e%2e/private.json ../upgrade-status/notes.json ../../../etc/passwd; do c=$(code "/upgrade-status/$u"); OUT+="$c $u"$'\n'; ! grep -qE 'private|root:' "$T/body" || bad=1; done; check "no way out of the folder" $bad
rm -rf /usr/share/clustereye/upgrade-status /usr/share/clustereye/private.json; [[ "$(code /upgrade-status/$ID.json)" == 404 ]]; check "no folder: 404" $?
systemctl start clustereye-api

# ── No file of root's under a name that others can guess ──
cp "$T/conf" $C; real=$(type -P mktemp); fake mktemp <<X
out=\$($real "\$@"); echo "made \$out" >> $T/fake.log; echo "\$out"; [[ -d "\$out" ]] || ln -s /root/target "\$out.tmp"
X
echo precious > /root/target; run lib eval 'nginx::detect_listen; tls::migrate; nginx::prepare; nginx::refresh'; fake_log > "$T/calls"; no_fakes
[[ $RC == 0 && "$(cat /root/target)" == precious ]] && grep -q '^made' "$T/calls"; check "a link that waits beside the temporary file is not followed" $?
fake mktemp <<< 'exit 1'; cp $C "$T/now"; run lib eval 'nginx::_render_conf'; no_fakes; [[ $RC == 1 ]] && cmp -s $C "$T/now"; check "no temporary folder: stops" $?
finish
