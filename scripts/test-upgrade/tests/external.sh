#!/usr/bin/env bash
# install.sh looks at an external InfluxDB and ClickHouse before it installs. The
# server here answers as InfluxDB 2.7 did; of ClickHouse only the port matters.
source /repo/scripts/test-upgrade/helpers.sh
cat > "$T/servers.py" <<'X2'
import http.server, socketserver, sys, threading, time, urllib.parse
T = sys.argv[1]
class Influx(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def answer(self, code, body, version="v2.7.12"):
        self.send_response(code)
        if version: self.send_header("X-Influxdb-Version", version)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body.encode())
    def do_GET(self):
        u = urllib.parse.urlsplit(self.path); q = dict(urllib.parse.parse_qsl(u.query)); mode = open(T + "/mode").read().strip()
        open(T + "/influx", "a").write("%s %s %s %s\n" % (self.command, u.path, sorted(q.items()), self.headers["Authorization"]))
        if mode == "v1": return self.answer(404, "404 page not found", "1.8.10")
        if mode == "v3": return self.answer(401, '{"error":"the request was not authenticated"}', None)
        if mode == "hang": time.sleep(60)
        if mode == "redirect": self.send_response(307); self.send_header("Location", "http://127.0.0.1:1/"); self.end_headers(); return
        if self.headers["Authorization"] != 'Token t"o\\k': return self.answer(401, '{"code":"unauthorized","message":"unauthorized access"}')
        if q.get("org") != "my org&x": return self.answer(404, '{"code":"not found","message":"organization name \\"%s\\" not found"}' % q.get("org"))
        if q.get("name") != "b": return self.answer(404, '{\n\t"code": "not found",\n\t"message": "bucket \\"zz\\" not found"}')
        self.answer(200, '{\n\t"links": {},\n\t"buckets": [{"name":"b"}]}')
class ClickHouse(socketserver.StreamRequestHandler):
    def handle(self): open(T + "/clickhouse", "ab").write(self.rfile.read())
socketserver.ThreadingTCPServer.allow_reuse_address = True
class Dual(socketserver.ThreadingTCPServer): daemon_threads = True
threading.Thread(target=Dual(("127.0.0.1", 18086), Influx).serve_forever, daemon=True).start()
Dual(("127.0.0.1", 19000), ClickHouse).serve_forever()
X2
mode() { echo "$1" > "$T/mode"; }
mode ""
python3 "$T/servers.py" "$T" & servers=$!
until (: > /dev/tcp/127.0.0.1/19000) 2>/dev/null && (: > /dev/tcp/127.0.0.1/18086) 2>/dev/null; do sleep 0.1; done
rm -rf /etc/clustereye /var/lib/clustereye-upgrade
NOTHING="Nothing of ClusterEye was installed or changed"
passed() { [[ $RC == 0 && "$OUT" == *"[OK]"* && "$OUT" != *WARN* ]]; }
warned() { [[ $RC == 0 && "$OUT" == *"[WARN]"*"$1"* && "$OUT" == *"=1"* && "$OUT" != *"[OK]"* ]] && quiet; }
refused() { [[ $RC == 1 && "$OUT" == *"[ERR]"*"$1"*"$NOTHING"* ]] && quiet; }
quiet() { [[ "$OUT" != *'o\k'* && "$OUT" != *'p w$'* && "$OUT" != *hidden* ]]; }

# ── InfluxDB ──
influx() { # [<code>]
  run lib eval 'CE_INFLUXDB=external CE_INFLUXDB_URL=http://127.0.0.1:18086 CE_INFLUXDB_TOKEN="t\"o\\k" CE_INFLUXDB_ORG="my org&x" CE_INFLUXDB_BUCKET=b; '"${1:-}"' influxdb::check_external; echo "=${#EXTERNAL_NOTES[@]}"'
}
influx; passed; check "InfluxDB: token, organization and bucket are right" $?
OUT=$(cat "$T/influx"); [[ "$OUT" == 'GET /api/v2/buckets '*"('org', 'my org&x')"*'Token t"o\k' ]]; check "it only asks, and the values arrive unchanged" $?
influx 'CE_INFLUXDB_URL+=/;'; passed; check "InfluxDB: an address with / at its end" $?
https_proxy=http://127.0.0.1:1 http_proxy=http://127.0.0.1:1 influx; passed; check "InfluxDB: no proxy of root's, the API has none" $?
influx 'CE_INFLUXDB_TOKEN="bad o\\k";'; refused "does not accept the token"; check "InfluxDB: wrong token: refused" $?
influx 'CE_INFLUXDB_ORG=zz;'; refused '"zz" (--influxdb-org)'; check "InfluxDB: no such organization: refused" $?
influx 'CE_INFLUXDB_BUCKET=zz;'; refused '"zz" (--influxdb-bucket)'; check "InfluxDB: no such bucket: refused" $?
influx 'CE_INFLUXDB_URL=influx.example.com:8086;'; refused "http:// or https://"; check "InfluxDB: an address that the API cannot use: refused" $?
influx 'CE_INFLUXDB_URL=http://me:hidden@127.0.0.1:1;'; warned "could not be reached"; check "InfluxDB: does not answer: a warning, without the password of the address" $?
influx 'CE_INFLUXDB_URL=http://nowhere.invalid:8086;'; warned "could not be reached"; check "InfluxDB: unknown host: a warning" $?
influx 'CE_INFLUXDB_URL=https://127.0.0.1:18086;'; warned "could not be reached"; check "InfluxDB: TLS that fails: a warning" $?
for m in v1 v3 redirect; do mode $m; influx; warned "HTTP"; check "InfluxDB: another version ($m): a warning, the installation goes on" $?; done
mode hang; SECONDS=0; influx; warned "could not be reached" && (( SECONDS < 30 )); check "InfluxDB: no answer: a time limit" $?; mode ""
for c in 'CE_INFLUXDB_URL="";' 'CE_INFLUXDB_TOKEN="";' 'CE_INFLUXDB=local;' 'CE_INFLUXDB=none;'; do influx "$c"; [[ $RC == 0 && "$OUT" == "=0" ]]; check "InfluxDB: $c nothing to check" $?; done

# ── ClickHouse: only whether the port can be reached ──
printf 'p w$' > "$T/password"   # not in the arguments of the test itself
click() { # [<code>]
  run lib eval 'CE_CLICKHOUSE=external CE_CLICKHOUSE_HOST=127.0.0.1 CE_CLICKHOUSE_PORT=19000 CE_CLICKHOUSE_USER=ce CE_CLICKHOUSE_PASSWORD=$(cat '"$T"'/password) CE_CLICKHOUSE_DATABASE=mydb; '"${1:-}"' clickhouse::check_external; echo "=${#EXTERNAL_NOTES[@]}"'
}
told() { [[ "$OUT" == *'The database "mydb" must already exist there. That and the login are not checked here'* ]]; }
click; passed && told; check "ClickHouse: can be reached; the rest is told" $?
sleep 0.3; [[ -e "$T/clickhouse" && ! -s "$T/clickhouse" ]]; check "nothing is sent to it" $?
for h in localhost '[::ffff:127.0.0.1]'; do click "CE_CLICKHOUSE_HOST=$h;"; passed; check "ClickHouse: as $h" $?; done
click 'CE_CLICKHOUSE_PORT=1;'; warned "127.0.0.1:1 could not be reached" && told; check "ClickHouse: does not answer: a warning" $?
click 'CE_CLICKHOUSE_HOST=nowhere.invalid;'; warned "could not be reached"; check "ClickHouse: unknown host: a warning" $?
click 'CE_CLICKHOUSE_HOST=a/../b;'; warned "could not be reached"; check "ClickHouse: no address: the same" $?
SECONDS=0; click 'timeout() { command timeout "${@:1:4}" -c "sleep 60"; };'; warned "could not be reached" && (( SECONDS >= 9 && SECONDS < 20 )); check "ClickHouse: no answer: a time limit" $?
for c in 'CE_CLICKHOUSE_HOST="";' 'CE_CLICKHOUSE_PASSWORD="";' 'CE_CLICKHOUSE=local;'; do click "$c"; [[ $RC == 0 && "$OUT" == "=0" ]]; check "ClickHouse: $c nothing to check" $?; done

# ── Not in "ps" ──
(while :; do cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n'; done > "$T/ps") & watcher=$!
mode hang; (influx); mode ""; (click); kill $watcher; grep -q 'curl' "$T/ps" && ! grep -qF -e 'o\k' -e 'p w$' "$T/ps"; check "token and password are in no process's arguments" $?

# ── The settings that an installed server has: never a refusal ──
install_old 1.6.81 1.6.90; E=/etc/clustereye/secrets.env
setting() { (cd / && runuser -u clustereye -- tee -a $E <<< "$1" > /dev/null); }
setting INFLUXDB_URL=http://127.0.0.1:18086; setting INFLUXDB_TOKEN=wrong; setting INFLUXDB_ORG=o; setting INFLUXDB_BUCKET=b; setting INFLUXDB_ENABLED=true
kept() { run lib eval "$1=external; $2::choose_mode; $2::check_external; echo \"=\${#EXTERNAL_NOTES[@]}\""; }
export CE_INFLUXDB_OPTIONS=0 CE_INFLUXDB_URL="" CE_INFLUXDB_TOKEN="" CE_CLICKHOUSE_OPTIONS=0 CE_CLICKHOUSE_HOST="" CE_CLICKHOUSE_PORT=9000 CE_CLICKHOUSE_PASSWORD=""
kept CE_INFLUXDB influxdb; warned "does not accept the token"; check "installed: a wrong token is a warning" $?
setting INFLUXDB_ENABLED=false; kept CE_INFLUXDB influxdb; [[ $RC == 0 && "$OUT" != *WARN* ]]; check "installed: switched off, not checked" $?
setting INFLUXDB_ENABLED=true; fake runuser <<< "echo \"\$*\" >> $T/as; exec $(type -P runuser) \"\$@\""; kept CE_INFLUXDB influxdb; no_fakes; [[ "$(cat "$T/as")" == *"-u clustereye -- bash"* && "$(cat "$T/as")" != *wrong* ]]; check "installed: asked as clustereye, who can write them" $?
setting CLICKHOUSE_ADDR=127.0.0.1:19000; setting CLICKHOUSE_USERNAME=ce; setting CLICKHOUSE_PASSWORD=geheim; setting CLICKHOUSE_DATABASE=mydb; setting CLICKHOUSE_ENABLED=true
kept CE_CLICKHOUSE clickhouse; passed && told; check "installed: ClickHouse with the stored settings" $?
setting CLICKHOUSE_ADDR=127.0.0.1:1; kept CE_CLICKHOUSE clickhouse; warned "could not be reached" && [[ "$OUT" != *geheim* ]]; check "installed: ClickHouse does not answer: a warning" $?
unset CE_INFLUXDB_OPTIONS CE_INFLUXDB_URL CE_INFLUXDB_TOKEN CE_CLICKHOUSE_OPTIONS CE_CLICKHOUSE_HOST CE_CLICKHOUSE_PASSWORD
kill $servers
finish
