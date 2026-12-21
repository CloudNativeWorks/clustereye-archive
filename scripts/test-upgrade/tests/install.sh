#!/usr/bin/env bash
# install.sh: the upgrade lock, and what it does when ClusterEye works or not.
# The steps that install packages are stubs here; the rest runs for real.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
export CE_VERIFY_LIMIT=4 CE_VERIFY_SCHEMA_LIMIT=8
start_site; publish 1.6.82 1.6.91
install_old 1.6.81 1.6.90; state > "$T/before"
mkdir -p $U; echo 'components=api ui' > $U/in-progress
install_run() { run timeout 120 bash "$SRC/install.sh" --domain=ce.example.com --api-version=1.6.82 --ui-version=1.6.91 "$@"; }

exec 8>> $U/lock; flock 8; install_run; flock -u 8; exec 8>&-
[[ $RC == 1 && "$OUT" == *"Another upgrade is running"* && -e $U/in-progress ]] && state | cmp -s "$T/before" -; check "refused while an upgrade runs, nothing changed" $?

stub() { local f; for f in "$@"; do grep -ohE "\b$f::[a-z_]+" "$REPO/deploy/standalone/install.sh" | sort -u | while read -r fn; do echo "$fn() { :; }"; done > "$SRC/lib/$f.sh"; done; }

# With every step stubbed: the order, and the lock is free afterwards.
stub preflight user dirs secrets postgresql influxdb clickhouse config tls nginx journald systemd firewall verify
printf 'download::fetch() { flock -n %s/lock true && echo "NOT LOCKED"; return 0; }\n' $U >> "$SRC/lib/download.sh"
install_run
[[ $RC == 0 && "$OUT" != *"NOT LOCKED"* && ! -e $U/in-progress ]]; check "holds the lock while it installs, then removes in-progress" $?
flock -n $U/lock true; check "and releases it" $?
[[ "$(grep -c 'rollback.sh' "$REPO/deploy/standalone/install.sh")" == 2 ]]; check "curl | bash downloads what it needs for that" $?

# ── Only the packages stubbed ──
rm -rf /run/ce-test/standalone; cp -R "$REPO/deploy/standalone" "$SRC"
stub preflight journald firewall
echo 'influxdb::_install_local() { secrets::write_influxdb_fields http://localhost:8086 "new-$RANDOM" clustereye clustereye true; }' >> "$SRC/lib/influxdb.sh"
echo 'clickhouse::_install_local() { secrets::write_clickhouse_fields 127.0.0.1:9000 clustereye clustereye "new-$RANDOM" true; }' >> "$SRC/lib/clickhouse.sh"
echo 'preflight::run() { CE_OS_FAMILY=debian; }' >> "$SRC/lib/preflight.sh"
cat >> "$SRC/lib/postgresql.sh" <<'X'
postgresql::check_external() { :; }
postgresql::_install_local() { secrets::write_db_fields localhost 5432 clustereye x clustereye disable; }
X
cp -R "$SRC" "$T/install-src"
fresh() { # a server without ClusterEye
  systemctl stop clustereye-api; systemctl stop nginx
  rm -rf /etc/clustereye /var/lib/clustereye /var/lib/clustereye-upgrade /etc/nginx/clustereye /etc/nginx/conf.d/clustereye.conf* \
    /usr/share/clustereye /usr/local/bin/clustereye-api /etc/systemd/system/clustereye-api.service /etc/systemd/system/clustereye-upgrade*
  rm -f /run/ce-test/api-behaviour*
}
complete() { [[ $RC == 0 && "$OUT" == *"Installation Complete"* && "$(marker)" == "api=1.6.82 ui=1.6.91 " ]]; }
incomplete() { [[ $RC == 1 && "$OUT" != *"Installation Complete"* && "$OUT" == *"The installation is not complete: $1"* && ! -e $U/installed-versions ]] && flock -n $U/lock true; }

fresh; install_run; complete && [[ "$OUT" == *"All health checks passed"* ]]; check "a new server: complete, versions recorded" $?
install_run; complete; check "a second run as well" $?
[[ ! -e $U/status.json ]]; check "no status.json: that is for upgrades" $?
[[ "$(cat $U/helper-version)" == 1 && -f /etc/systemd/system/clustereye-upgrade.path && "$(stat -c '%U %a' /var/lib/clustereye/upgrade /usr/share/clustereye/upgrade-status)" == $'clustereye 700\nroot 755' ]]; check "the upgrade helper is installed" $?

fresh; api_behaviour crash; install_run
incomplete "the API keeps crashing" && [[ ! -e $U/helper-version ]]; check "API in a restart loop: not complete, exit 1, no versions recorded, no helper" $?
[[ "$OUT" == *"systemctl status clustereye-api"* && "$OUT" == *"journalctl -u clustereye-api"* && "$OUT" == *"same command again"* ]]; check "with the commands to look at it" $?
key=$(grep ENCRYPTION_KEY /etc/clustereye/secrets.env); api_behaviour ok; install_run
complete && [[ -n "$key" && "$(grep ENCRYPTION_KEY /etc/clustereye/secrets.env)" == "$key" ]]; check "after the correction the same command completes it, with the same keys" $?
fresh; api_behaviour flap; CE_VERIFY_SETTLE=5 install_run; [[ $RC == 1 && "$OUT" != *"Installation Complete"* ]]; check "an API that starts and then crashes" $?
fresh; api_behaviour hang; install_run; incomplete "the API does not report that it is healthy"; check "an API that never answers" $?
fresh; api_behaviour wrong_version; install_run; incomplete "the API reports version 1.6.81 instead of 1.6.82"; check "another API than the installed one answers" $?

fresh; api_behaviour no_grpc; install_run; incomplete "nginx does not reach the API for agents"; check "agents cannot connect: not complete" $?
# As SELinux does: nginx gets no connection to the API, which itself works.
fresh; sed -i 's/127.0.0.1:8080/127.0.0.1:8079/' "$SRC/templates/nginx.conf"; install_run
incomplete "nginx does not reach the API" && [[ "$OUT" != *SELinux* ]] && served_ui >/dev/null; check "API calls through nginx fail, though API and UI work: not complete" $?
cp "$T/install-src/templates/nginx.conf" "$SRC/templates/nginx.conf"; install_run; complete; check "and complete once that works" $?

# An earlier installation's record does not describe the new files.
api_behaviour crash; install_run; incomplete "the API keeps crashing"; check "a failed second run leaves no outdated record" $?
run lib download::installed_version api; [[ "$OUT" == 1.6.82 ]]; check "and upgrade.sh still finds the installed version" $?

# Old versions had no stamp in their files, and can still be installed.
fresh
cat >> "$SRC/lib/download.sh" <<'X'
eval "$(declare -f download::fetch | sed '1s/.*/download::fetch_real()/')"
download::fetch() { download::fetch_real; sed -i 's/buildinfo.Version/x/' "$BINARY_DEST"; rm "$FRONTEND_DEST/version.json"; }
X
install_run; complete && [[ "$OUT" == *"does not tell its version"* ]]; check "old versions that do not tell their version" $?
cp "$T/install-src/lib/download.sh" "$SRC/lib/download.sh"

# ── External PostgreSQL ──
fresh; install_run --postgres=external
incomplete "the settings of the external PostgreSQL are missing" && [[ "$OUT" == *"secrets.env"* && "$OUT" != *"same command again"* ]]; check "placeholders for the database: not complete" $?
cp "$REPO/deploy/standalone/lib/postgresql.sh" "$SRC/lib/postgresql.sh"
fresh; fake psql <<'X'
echo missing:pg_trgm
X
install_run --postgres=external --postgres-host=db.example.com --postgres-password=secret
[[ $RC == 1 && "$OUT" == *"pg_trgm"* && ! -e /etc/clustereye && ! -e /usr/local/bin/clustereye-api && ! -e $U/installed-versions ]]; check "no pg_trgm on the external server: refused before anything is installed" $?
no_fakes

# ── A second run on a server with an external database ──
S=/etc/clustereye/secrets.env
fake psql <<< 'echo missing:'
EXT=(--postgres=external --postgres-host=db.example.com --postgres-password=secret --postgres-user=ce --postgres-port=6432)
fresh; install_run "${EXT[@]}"; complete; check "external: complete" $?
same_db() { diff <(grep ^DB_ "$T/secrets") <(grep ^DB_ $S) > /dev/null; }   # the stubs write the others anew
kept() { complete && same_db && [[ "$OUT" == *"stay as they are"* ]]; }
sed -i 's/^DB_PASSWORD=.*/DB_PASSWORD="se cret"/' $S; cp $S "$T/secrets"
install_run --postgres=external; kept; check "--postgres=external without settings: secrets.env untouched, quotes too" $?
install_run; kept && [[ "$OUT" == *"uses the external PostgreSQL on db.example.com"* ]] && ! grep -q postgresql /etc/systemd/system/clustereye-api.service; check "without --postgres: stays external, and says so" $?
state > "$T/before"; m=$(marker)
refused() { [[ $RC == 1 && "$OUT" == *"$1"* && "$OUT" == *"Nothing was changed"* && "$(marker)" == "$m" ]] && state | cmp -s "$T/before" - && served_api > /dev/null; }
install_run --postgres=local; refused "db.example.com"; check "--postgres=local: refused before anything changes" $?
install_run --postgres=external --postgres-password=new; refused "both --postgres-host and --postgres-password"; check "only a part of the settings: refused" $?
install_run --postgres=external --postgres-host=db2.example.com --postgres-password=new; complete && grep -q '^DB_HOST=db2' $S; check "complete new settings are taken" $?
sed -i 's/^DB_PASSWORD=.*/DB_PASSWORD=CHANGE_ME/' $S; cp $S "$T/secrets"; install_run
incomplete "the settings of the external PostgreSQL are missing" && same_db; check "a host without a password: kept, not complete" $?
no_fakes

# ── A second run on a server with an external InfluxDB and ClickHouse ──
cp "$T/install-src/lib/postgresql.sh" "$SRC/lib/postgresql.sh"
only() { grep "^$1_" $S; }   # the settings of one service
IDB=(--influxdb=external --influxdb-url=https://influx.example.com --influxdb-token=tok --influxdb-org=o --influxdb-bucket=b)
CH=(--clickhouse=external --clickhouse-host=ch.example.com --clickhouse-password=pw --clickhouse-user=u --clickhouse-port=9440)
fresh; install_run "${IDB[@]}" "${CH[@]}"; complete; check "external InfluxDB and ClickHouse: complete" $?
sed -i 's/^CLICKHOUSE_PASSWORD=.*/CLICKHOUSE_PASSWORD="p w"/' $S; cp $S "$T/secrets"
for o in "" "--influxdb=external --clickhouse=external"; do
  install_run $o; complete && diff <(grep -E '^(INFLUXDB|CLICKHOUSE)_' "$T/secrets") <(grep -E '^(INFLUXDB|CLICKHOUSE)_' $S) > /dev/null && [[ "$OUT" == *"InfluxDB settings"*"stay as they are"*"ClickHouse settings"*"stay as they are"* ]]; check "second run ${o:-without options}: both stay external, settings untouched" $?
done
install_run; [[ "$OUT" == *"external InfluxDB on https://influx.example.com"*"external ClickHouse on ch.example.com:9440"* ]] && ! grep -q influxdb.service /etc/systemd/system/clustereye-api.service; check "and it says so" $?
state > "$T/before"; m=$(marker)
install_run --influxdb=local; refused "INFLUXDB_URL"; check "--influxdb=local: refused before anything changes" $?
install_run --clickhouse=local; refused "CLICKHOUSE_ADDR"; check "--clickhouse=local: the same" $?
install_run --influxdb-token=new; refused "both --influxdb-url and --influxdb-token"; check "a part of new InfluxDB settings: refused" $?
install_run --clickhouse=external --clickhouse-host=x; refused "both --clickhouse-host and --clickhouse-password"; check "a part of new ClickHouse settings: refused" $?
install_run --influxdb=typo; [[ $RC == 1 && "$OUT" == *"Invalid --influxdb"* ]] && state | cmp -s "$T/before" -; check "an unknown InfluxDB mode: refused at once" $?
install_run --clickhouse=none; [[ $RC == 1 && "$OUT" == *"Invalid --clickhouse"* ]] && state | cmp -s "$T/before" -; check "an unknown ClickHouse mode: the same" $?
install_run --influxdb-url=https://i2.example.com --influxdb-token=t2 --clickhouse-host=ch2 --clickhouse-password=p2; complete && grep -q '^INFLUXDB_URL=https://i2' $S && grep -q '^CLICKHOUSE_ADDR=ch2:9000' $S; check "complete new settings are taken" $?
# On this host, but not as install.sh sets them up: a tunnel or the administrator's own.
for kv in INFLUXDB_URL=http://localhost:8087 INFLUXDB_URL=http://127.0.0.1:8086 INFLUXDB_ORG=mine INFLUXDB_BUCKET=mine CLICKHOUSE_ADDR=127.0.0.1:9440 CLICKHOUSE_ADDR=localhost:9000 CLICKHOUSE_DATABASE=mine CLICKHOUSE_USERNAME=mine; do
  fresh; install_run; complete || check "local" 1
  k=${kv%%=*} p=${kv%%_*} o=influxdb; [[ $p == INFLUXDB ]] || o=clickhouse
  sed -i "s#^$k=.*#$kv#" $S; only $p > "$T/one"; install_run
  complete && only $p | cmp -s "$T/one" -; check "$kv: not set up by install.sh, stays" $?
  state > "$T/before"; m=$(marker); install_run --$o=local; refused "did not set up here"; check "and --$o=local is refused" $?
done
fresh; install_run; only INFLUXDB > "$T/one"; only CLICKHOUSE > "$T/two"; install_run; complete && [[ "$OUT" != *external* ]] && ! only INFLUXDB | cmp -s "$T/one" - && ! only CLICKHOUSE | cmp -s "$T/two" -; check "both local, as install.sh set them up: local as before" $?
install_run "${IDB[@]}"; install_run --influxdb=none; complete && grep -qx INFLUXDB_ENABLED=false $S; check "--influxdb=none is an explicit choice" $?
fresh; install_run --influxdb=external --clickhouse=external; complete && grep -qx INFLUXDB_URL=CHANGE_ME $S && grep -qx CLICKHOUSE_ADDR=CHANGE_ME:9000 $S; check "without settings: placeholders as before" $?
install_run; complete && grep -qx INFLUXDB_URL=http://localhost:8086 $S && grep -qx CLICKHOUSE_ADDR=127.0.0.1:9000 $S; check "placeholders are nothing to keep" $?
sed -i 's#^INFLUXDB_URL=.*#INFLUXDB_URL=https://me:hidden@i.example.com#' $S; install_run; [[ "$OUT" == *"https://i.example.com"* && "$OUT" != *hidden* ]]; check "no password of a URL on the terminal" $?
# An external PostgreSQL that is reached through this host.
cp "$REPO/deploy/standalone/lib/postgresql.sh" "$SRC/lib/postgresql.sh"; fake psql <<< 'echo missing:'
fresh; install_run --postgres=external --postgres-host=127.0.0.1 --postgres-port=6432 --postgres-user=ce_app --postgres-password=secret; complete || check "tunnel" 1
only DB > "$T/one"; install_run; complete && only DB | cmp -s "$T/one" - && [[ "$OUT" == *"external PostgreSQL on 127.0.0.1, port 6432"* ]]; check "PostgreSQL through a tunnel on this host: stays" $?
state > "$T/before"; m=$(marker); install_run --postgres=local; refused "127.0.0.1, port 6432"; check "and --postgres=local is refused" $?
no_fakes

# ── A download that fails on a second run ──
cp "$T/install-src/lib/postgresql.sh" "$SRC/lib/postgresql.sh"
fresh; install_run; state > "$T/before"; m=$(marker); publish 1.6.83 1.6.92; mv "$SITE/downloads/ui/v1.6.92/clustereye.tar.gz" "$T/tgz"
run timeout 120 bash "$SRC/install.sh" --domain=ce.example.com --api-version=1.6.83 --ui-version=1.6.92
[[ $RC == 1 && -n "$m" && "$(marker)" == "$m" && "$(served_api)" == *1.6.82* ]] && state | cmp -s "$T/before" -; check "a failed download: the running server and its record stay" $?

# ── No download stays behind ──
left_behind() { compgen -G '/usr/local/bin/clustereye-api.*' || compgen -G '/usr/share/clustereye/web.*' || compgen -G "$T/tmp/*"; }
mkdir -p "$T/tmp"
TMPDIR="$T/tmp" run timeout 120 bash "$SRC/install.sh" --domain=ce.example.com --api-version=1.6.83 --ui-version=1.6.92; OUT+=$(left_behind)
[[ $RC == 1 && "$OUT" == *"Failed to download UI"* ]] && ! left_behind > /dev/null; check "the UI cannot be downloaded: the API's file is removed" $?
fresh; TMPDIR="$T/tmp" run timeout 120 bash "$SRC/install.sh" --domain=ce.example.com --api-version=1.6.83 --ui-version=1.6.92; [[ $RC == 1 ]] && ! left_behind > /dev/null; check "also on a new server" $?
mv "$T/tgz" "$SITE/downloads/ui/v1.6.92/clustereye.tar.gz"; real=$(type -P tar)
for s in HUP INT TERM; do
  fake tar <<< "touch $T/in-tar; sleep 2; exec $real \"\$@\""; rm -f "$T/in-tar"
  TMPDIR="$T/tmp" setsid env --default-signal=INT bash "$SRC/install.sh" --domain=ce.example.com --api-version=1.6.83 --ui-version=1.6.92 > "$T/out" 2>&1 & pid=$!
  for _ in $(seq 1 200); do [[ -e "$T/in-tar" ]] && break; sleep 0.1; done
  [[ -e /usr/local/bin/clustereye-api.new ]]; before=$?
  kill -$s -- -$pid; wait $pid; RC=$?; no_fakes; OUT="$(tail -n 5 "$T/out") $(left_behind)"
  [[ $before == 0 && $RC != 0 ]] && ! left_behind > /dev/null; check "SIG$s in the middle: nothing is left" $?
done

# ── Another database name ──
fresh; for o in --postgres=local "--postgres=external --postgres-host=db.example.com --postgres-password=x"; do
  install_run $o --postgres-dbname=mydb; [[ $RC == 1 && "$OUT" == *'always uses the database "clustereye"'*"Nothing was changed"* && "$OUT" != *"Installing api"* && ! -e /etc/clustereye && ! -e $U/installed-versions ]]; check "$o --postgres-dbname=mydb: refused at once" $?
done
install_run --postgres-dbname=clustereye; complete; check "--postgres-dbname=clustereye is accepted" $?
install_run --postgres-dbname=clustereye; complete; check "also alone on a second run" $?
run bash "$SRC/install.sh" --help; [[ "$OUT" == *--postgres-host* && "$OUT" != *dbname* ]] && ! grep -q -- --postgres-dbname "$REPO/index.html" "$REPO/releases.json"; check "it is in no help" $?

# ── External services that do not work ──
fresh; install_run --influxdb=external --influxdb-url=http://127.0.0.1:1 --influxdb-token=tok --clickhouse=external --clickhouse-host=127.0.0.1 --clickhouse-port=1 --clickhouse-password=pw
complete && [[ "$OUT" == *"Installation Complete"*"Attention:   InfluxDB on http://127.0.0.1:1 could not be reached"*"Attention:   ClickHouse on 127.0.0.1:1 could not be reached"* ]]; check "not reachable: installed, and the summary says so" $?
fresh; install_run --influxdb=external --influxdb-url=influx:8086 --influxdb-token=tok; [[ $RC == 1 && "$OUT" == *"http:// or https://"* && ! -e /etc/clustereye && ! -e /usr/local/bin/clustereye-api ]]; check "certain that it cannot work: refused before anything is installed" $?

# ── While it waits ──
fresh; api_behaviour hang; CE_VERIFY_TELL=2 CE_VERIFY_SCHEMA_LIMIT=25 install_run
[[ $RC == 1 && "$OUT" == *"Still waiting (0 min): the API does not report"* ]]; check "a sign of life while it waits" $?

run bash "$SRC/install.sh" --help; [[ "$OUT" == *"Exit codes"* ]]; check "--help tells the exit codes" $?
rm -rf /run/ce-test/install-src   # the other test files run in the same container
! grep -rnE '(>|grep .*|rm .*|cat )/tmp/[A-Za-z_]' "$REPO/deploy/standalone" --include='*.sh'; check "no fixed file name in /tmp" $?
finish
