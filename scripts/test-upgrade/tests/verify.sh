#!/usr/bin/env bash
# verify::* against a running server, and what nginx::listens reads.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
CONF=/etc/nginx/conf.d/clustereye.conf
verify() { local pre="$1"; shift; run lib eval "$pre verify::upgrade '$1' '$2' || { echo \"reason: \$VERIFY_REASON\"; exit 1; }"; }
export CE_VERIFY_LIMIT=2 CE_VERIFY_SCHEMA_LIMIT=2

verify "" 1.6.81 1.6.90; [[ $RC == 0 ]]; check "both versions right" $?
verify "" "" ""; [[ $RC == 0 ]]; check "empty arguments: versions not compared" $?
verify "" 1.6.82 1.6.90; [[ $RC == 1 && "$OUT" == *"reason: the API reports version 1.6.81"* ]]; check "wrong API version" $?
verify "" 1.6.81 1.6.91; [[ $RC == 1 && "$OUT" == *"reason: nginx serves UI version 1.6.90"* ]]; check "wrong UI version" $?
systemctl stop nginx; verify "" "" ""; [[ $RC == 1 && "$OUT" == *"reason: nginx does not serve"* ]]; check "nginx down fails even with empty arguments" $?
verify "VERIFY_SKIP=ui" 1.6.81 ""; [[ $RC == 0 ]]; check "unless it is skipped" $?
systemctl start nginx; systemctl stop clustereye-api; CE_VERIFY_LIMIT=30 CE_VERIFY_SCHEMA_LIMIT=30 verify "" "" ""
[[ $RC == 1 && "$OUT" == *"reason: the API service has stopped"* ]]; check "stopped API service: fails without waiting for the limit" $?
systemctl start clustereye-api; wait_http http://127.0.0.1:8080/health
CE_VERIFY_SETTLE=4 verify "" 1.6.81 1.6.90; [[ $RC == 0 ]]; check "stays up for the settle time" $?

# The old version writes no phase file: the normal limit, not the long one.
api_behaviour hang; systemctl restart clustereye-api; rm -f /var/lib/clustereye/startup-phase; SECONDS=0
CE_VERIFY_SCHEMA_LIMIT=60 verify "VERIFY_RESTORING=1" 1.6.81 1.6.90; [[ $RC == 1 && $SECONDS -lt 20 ]]; check "restoring: the normal limit without a phase file" $?
echo schema > /var/lib/clustereye/startup-phase; SECONDS=0
CE_VERIFY_SCHEMA_LIMIT=60 verify "VERIFY_RESTORING=1" 1.6.81 1.6.90; [[ $RC == 1 && $SECONDS -lt 20 ]]; check "restoring: and with \"schema\" in it" $?
SECONDS=0; CE_VERIFY_LIMIT=1 CE_VERIFY_SCHEMA_LIMIT=8 verify "" 1.6.81 1.6.90; [[ $RC == 1 && $SECONDS -ge 7 && "$(phase)" == schema ]]; check "upgrading: the schema limit" $?
for make in 'mkfifo F' 'ln -s /dev/zero F' 'ln -s /root/target F' 'mkdir F'; do
  rm -rf /var/lib/clustereye/startup-phase; echo starting > /root/target; chmod 0600 /root/target
  runuser -u clustereye -- sh -c "${make//F//var/lib/clustereye/startup-phase}"; SECONDS=0
  verify "" 1.6.81 1.6.90; [[ $RC == 1 && $SECONDS -lt 30 && "$OUT" != *starting* ]]; check "hostile phase file ($make): the limits hold" $?
done
rm -rf /var/lib/clustereye/startup-phase; api_behaviour ok; systemctl restart clustereye-api; wait_http http://127.0.0.1:8080/health

# ── Where nginx listens ──
listens() { printf '%s\n' "$1" > "$T/conf"; cp $CONF "$T/conf.keep"; cp "$T/conf" $CONF; run lib nginx::listens; cp "$T/conf.keep" $CONF; }
listens 'upstream u { server 127.0.0.1:1; }
server { listen 443 ssl http2; listen [::]:443 ssl; server_name ~^x "" "~^y{2};" "*.d.e" _; }
server { listen 10.0.0.5:8080 http2; listen [fe80::1]; listen unix:/x; listen 10.0.0.6; server_name a.b c; # listen 5;
}'
[[ "$OUT" == $'1 https * 443 ce.d.e 443 ssl http2\n1 https [::] 443 ce.d.e [::]:443 ssl\n2 http 10.0.0.5 8080 a.b 10.0.0.5:8080 http2\n2 http [fe80::1] 80 a.b [fe80::1]\n2 http 10.0.0.6 80 a.b 10.0.0.6' ]]; check "nginx::listens" $?
cp $CONF "$T/conf.keep"
ui() { systemctl restart nginx; run lib eval 'verify::_ui 1.6.90 || { echo "$VERIFY_REASON"; exit 1; }'; [[ $RC == 0 ]]; }
only() { # <sed script for the old configuration without one of its two sites>
  sed "$1" "$T/conf.keep" > $CONF
}
only '/^    listen 443/s/443 ssl http2/127.0.0.1:8443 ssl/; s/listen 80 http2/listen 127.0.0.1:81 http2/'; ui; check "another port and address" $?
awk '/^server/ { n++ } n != 1' "$T/conf.keep" > $CONF; ui; check "only the plaintext h2c port" $?
sed -i 's/listen 80 http2/listen 80/' $CONF; ui; check "plaintext port without http2" $?
awk '/^server/ { n++ } n != 2' "$T/conf.keep" | sed 's/listen 443 ssl http2/listen 443 ssl proxy_protocol/' > $CONF; ui; check "proxy_protocol" $?
if [[ -e /proc/net/if_inet6 && "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == 0 ]]; then
  awk '/^server/ { n++ } n != 2' "$T/conf.keep" | sed 's/listen 443 ssl http2/listen [::]:443 ssl http2/' > $CONF; ui; check "IPv6 only" $?
fi
cp "$T/conf.keep" $CONF
printf 'server { listen 443 ssl default_server; listen 80 default_server; server_name x; ssl_certificate %s; ssl_certificate_key %s; return 200 "{\\"version\\":\\"6.6.6\\"}"; }\n' "$T/tls.crt" "$T/tls.key" > /etc/nginx/conf.d/aaa.conf
ui; check "another site is the default one on our ports" $?
rm /etc/nginx/conf.d/aaa.conf; systemctl restart nginx

# verify::wait, for install.sh
CE_API_VERSION=1.6.81 CE_UI_VERSION=1.6.90 CE_PORT=443 CE_HTTP_PORT=80 run lib verify::wait; [[ $RC == 0 && "$OUT" == *"All health checks passed"* ]]; check "verify::wait accepts an h2c-only port 80" $?
summary() { CE_API_VERSION=1.6.81 CE_UI_VERSION=1.6.90 CE_PORT=443 CE_HTTP_PORT=$1 CE_POSTGRES=local CE_INFLUXDB=local run lib eval 'verify::wait && verify::print_summary'; }
summary 80; [[ $RC == 0 && "$OUT" == *"Plain gRPC"* ]]; check "the summary names the port without TLS" $?
summary 81; [[ $RC == 0 && "$OUT" == *"Installation Complete"* && "$OUT" != *"Plain gRPC"* && "$OUT" == *"Port 81, without TLS, does not answer"* ]]; check "but not as usable when it does not answer" $?
# ── The API's log ──
fake journalctl <<X
for a; do case "\$a" in systemd-journald) exec cat $T/journald ;; -n) exec tail -n 20 $T/journal ;; esac; done
cat $T/journal
X
touch "$T/journald"
log() { fake_log > /dev/null; run lib eval "${1:-} verify::show_log"; }
sql() { for i in $(seq 1 25); do echo "	column_$i int4 NULL,"; done; }
setting() { echo "$1" >> /etc/clustereye/secrets.env; }
{ echo 'old line'; echo '2026-12-19T21:25:49Z | ERROR | ***first****'; echo '2026-12-19T21:25:50Z | FATAL | main.go:224 > ***tables**** error:PQ: COLUMN "X" DOES NOT EXIST'; sql; } > "$T/journal"
log 'VERIFY_STARTED=1234;'; [[ $RC == 0 && "$OUT" == *"last errors"*"***first****"*'COLUMN "X"'*"The last lines"*column_25* && "$(wc -l <<< "$OUT")" == 24 ]]; check "log: the reason is further up than the last lines: shown first" $?
[[ "$(cat "$T/fake.log")" == *"--since @1234 "* ]]; check "log: only since this start" $?
{ sql; echo 'panic: runtime error'; } > "$T/journal"; log; [[ "$OUT" != *"last errors"* && "$(grep -c panic <<< "$OUT")" == 1 ]]; check "log: an error among the last lines is not shown twice" $?
{ for i in $(seq 1 9); do echo "2026-12-19T21:25:49+03:00 | ERROR | number $i"; done; sql; } > "$T/journal"; log; [[ "$OUT" == *"number 5"*"number 9"* && "$OUT" != *"number 4"* ]]; check "log: the last five errors" $?
{ echo '{"level":"fatal","message":"json reason"}'; sql; } > "$T/journal"; log; [[ "$OUT" == *"json reason"* ]]; check "log: also in JSON" $?
sql > "$T/journal"; log; [[ $RC == 0 && "$OUT" != *"last errors"* && "$OUT" == *column_25* ]]; check "log: no error: the last lines only" $?
setting 'DB_PASSWORD="geheim&7"'; setting INFLUXDB_TOKEN=tok-abc-123
{ printf '\e[90m2026-12-19T21:25:49Z\e[0m | FATAL | \e[31mconnect geheim&7 GEHEIM&7 %s postgres://u:other@db/x password=third api_token: "fourth" %s\n' "$(printf 'a%.0s' $(seq 1 100))" "$(printf 'b%.0s' $(seq 1 900))"; sql; echo 'token tok-abc-123'; } > "$T/journal"; log
[[ "$OUT" == *"connect *** ***"*"u:***@db"* && "$OUT" != *$'\e'* && "$OUT" != *[gG][eE][hH][eE][iI][mM]* && "$OUT" != *other* && "$OUT" != *third* && "$OUT" != *fourth* && "$OUT" != *abc-123* ]]; check "log: no secrets and no escapes" $?
setting 'DB_PASSWORD=PA"SS\WORD9'; setting 'CLICKHOUSE_PASS=hunter22x'
{ printf '%s\n' '{"level":"error","message":"connect PA\"SS\\WORD9 pa"}' 'plain PA"SS\WORD9 and hunter22x' 'password =   spaced1 token:  spaced2' 'Authorization: Bearer abcDEF.123-x_y= rest' \
    'password="two words here" next' '{"password":"three \"q words","a":1}' 'msg=\"password=\\\"four words\\\" end\"' "secret='five words' next" 'MYSQL_PASS=sixsix api_key: seven7' 'compass: north, bypass = on'; } > "$T/journal"; log
OUT_SHOWN="$OUT"; bad=""; for s in 'WORD9' hunter22x spaced1 spaced2 abcDEF two words here three four five sixsix seven7; do [[ "$OUT" != *"$s"* ]] || bad+=" $s"; done
OUT+=$'\n'"shown:$bad"; [[ -z "$bad" && "$OUT" == *rest* && "$OUT" == *next* ]]; check "log: escaped, quoted, spaced and Bearer secrets are hidden as well" $?
{ echo 'time=x level=fatal msg="lower case reason"'; echo 'level=error msg=second'; sql; } > "$T/journal"; log; [[ "$OUT" == *"last errors"*"lower case reason"*second*"The last lines"* ]]; check "log: level=fatal and level=error" $?
[[ "$(awk '{ if (length($0) > m) m = length($0) } END { print m }' <<< "$OUT")" -le 400 ]]; check "log: long lines are cut" $?
# The level counts, not the word: SQL statements are in the log as well.
{ printf '\e[90m2026-12-20T06:47:37+03:00\e[0m | FATAL | \e[1mmain.go:220\e[0m ***the reason****\n'; for w in "CHECK (status IN ('PASS','FAIL','ERROR'))," "-- ERROR and FATAL" "x || ERROR || y" "a | ERROR | b" "RAISE EXCEPTION 'panic: %'" '2026-12-20T06:47:37Z | INFO  | ***SELECT ERROR | FATAL |***' '{"level":"info","message":"level=error"}'; do echo "$w"; echo "$w"; done; sql; } > "$T/journal"; log
[[ "$(sed -n '/last errors/,/The last lines/p' <<< "$OUT" | wc -l)" == 3 && "$OUT" == *"last errors"*"the reason"*"The last lines"* ]]; check "log: SQL text with the word ERROR is no error line" $?
echo 'fatal error: all goroutines are asleep' > "$T/journal"; sql >> "$T/journal"; log; [[ "$OUT" == *"last errors"*goroutines* ]]; check "log: Go's own errors" $?
[[ "$OUT" != *dropped* ]]; check "log: complete: nothing about journald" $?
printf 'Suppressed 2219 messages from clustereye-api.service\nSuppressed 9 messages from other.service\nSuppressed 1 messages from clustereye-api.service\n' > "$T/journald"; log 'VERIFY_STARTED=1234;'
[[ "$OUT" == *WARN*"dropped 2220 messages"*LogRateLimitIntervalSec=0* && "$(grep systemd-journald "$T/fake.log")" == *"--since @1234"* ]]; check "log: says when journald dropped messages of the API, and how to get them all" $?
no_fakes
run lib eval 'verify::start_api() { :; }; CE_POSTGRES=local CE_INFLUXDB=local systemd::install'; OUT=$(cat /etc/systemd/system/clustereye-api.service); [[ "$OUT" == *$'\nLogRateLimitIntervalSec=30s\nLogRateLimitBurst=20000\n'*"[Install]"* ]]; check "the API's unit has a limit of its own" $?
finish
