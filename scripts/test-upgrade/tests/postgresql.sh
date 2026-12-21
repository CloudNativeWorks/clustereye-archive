#!/usr/bin/env bash
# postgresql.sh: where the client tools are, which packages are installed and
# which extensions the server must offer.
source /repo/scripts/test-upgrade/helpers.sh
start_database
SQL() { (cd / && runuser -u postgres -- psql -XAtqh /tmp -p 5433 "$@"); }

# ── The tools. PGDG for RHEL puts pg_isready only into /usr/pgsql-16/bin ──
put_tool() { mkdir -p "$1"; printf '#!/bin/sh\nexit 0\n' > "$1/$2"; chmod 0755 "$1/$2"; }
put_tool /usr/pgsql-16/bin pg_only_there
run lib postgresql::_tool pg_only_there; [[ $RC == 0 && "$OUT" == /usr/pgsql-16/bin/pg_only_there ]]; check "found where PGDG puts it, outside PATH" $?
put_tool /usr/pgsql-9.6/bin pg_only_there; run lib postgresql::_tool pg_only_there; [[ "$OUT" == /usr/pgsql-16/bin/* ]]; check "the newest one" $?
put_tool /usr/lib/postgresql/99/bin pg_only_debian; run lib postgresql::_tool pg_only_debian; [[ "$OUT" == /usr/lib/postgresql/99/bin/pg_only_debian ]]; check "and where Debian puts it" $?
put_tool /usr/pgsql-16/bin psql; run lib postgresql::_tool psql; [[ "$OUT" == /usr/bin/psql ]]; check "PATH comes first, for Debian's pg_wrapper" $?
run lib eval 'x=$(postgresql::_tool pg_nowhere) || echo "none$x"'; [[ "$OUT" == none ]]; check "nowhere" $?
rm -rf /usr/pgsql-16 /usr/pgsql-9.6 /usr/lib/postgresql/99

# ── A local installation, with fake package managers ──
fakes() {
  no_fakes; fake_log >/dev/null
  # PostgreSQL's own commands reach the test database.
  fake sudo <<'X'
shift 2
export PGHOST=/tmp PGPORT=5433
cd / && exec runuser -u postgres -- "$@"
X
  fake dnf < /dev/null; fake apt-get < /dev/null; fake pg_createcluster < /dev/null
  fake rpm <<'X'
[[ "$1" != -E ]] || echo 9
X
}
local_run() { # <family> [<code before>]
  fakes
  run lib eval "CE_OS_FAMILY=$1 CE_POSTGRES=local; sleep() { :; }
    postgresql::_add_pgdg_debian() { :; }; secrets::write_db_fields() { echo written; }; postgresql::_configure_hba() { :; }
    ${2:-} postgresql::setup"
  LOG=$(fake_log)
}
have=$(SQL -c "SELECT count(*) FROM pg_available_extensions WHERE name = 'pg_trgm'")
need() { sed "s/'pg_trgm', 9/'$1', 9/" "$REPO/deploy/standalone/lib/postgresql.sh" > "$SRC/lib/postgresql.sh"; } # <extension in place of pg_trgm>
# The Rocky image has no contrib package, and so no pg_trgm.
[[ $have == 1 ]] || need plpgsql
install -d /usr/pgsql-16/bin /var/lib/pgsql/16/data /var/lib/postgresql/16/main; touch /var/lib/pgsql/16/data/PG_VERSION
cp -L "$DB_BIN/pg_isready" /usr/pgsql-16/bin/; hide_cmd pg_isready
local_run rhel
[[ $RC == 0 && "$OUT" == *written* ]]; check "RHEL: pg_isready outside PATH does not stop the installation" $?
OUT="$LOG"; [[ "$LOG" == *"dnf install"*"postgresql16-contrib"* ]]; check "RHEL: installs the contrib package" $?
unhide_cmd pg_isready; rm -rf /usr/pgsql-16
local_run debian; [[ $RC == 0 && "$LOG" == *"apt-get "*" install"*"postgresql-16 "* ]]; check "Debian: its server package has the extensions" $?
need no_such_one; local_run debian; need pg_trgm; [[ $RC == 1 && "$OUT" == *"missing:no_such_one"* && "$OUT" != *written* ]]; check "a local server without them: stops with the reason" $?
local_run debian 'postgresql::_tool() { echo /bin/false; };'; [[ $RC == 1 && "$OUT" == *"failed to start"* ]]; check "a server that does not start still stops it" $?
no_fakes

# ── An external server ──
external() { # <env assignments>
  run lib eval "CE_OS_FAMILY=debian CE_POSTGRES=external CE_POSTGRES_HOST=127.0.0.1 CE_POSTGRES_PORT=5433 CE_POSTGRES_USER=clustereye CE_POSTGRES_PASSWORD='p\$a#s \"x\"' CE_POSTGRES_SSLMODE=disable; $1 postgresql::check_external"
}
external ""
if [[ $have == 1 ]]; then [[ $RC == 0 && "$OUT" == *OK* ]]; check "external server with the extensions" $?
else [[ $RC == 1 && "$OUT" == *"pg_trgm"* && "$OUT" == *contrib* ]]; check "external server without the contrib package: refused" $?; fi
query() { run lib eval 'echo "$PG_EXTENSIONS_SQL"'; SQL -c "$(sed "$1" <<< "$OUT")"; }
[[ "$(query 's/pg_trgm/no_such_one/')" == "missing:no_such_one" ]]; check "the query finds a missing one" $?
[[ "$(query "s/'pg_trgm'/'plpgsql'/; s/'pgcrypto'/'no_such_one'/")" == "missing:" ]]; check "pgcrypto is only needed before PostgreSQL 13" $?
PGHOST=/nowhere PGOPTIONS=--bad external ""; [[ "$OUT" == *step* || "$OUT" == *STEP* ]] && [[ "$OUT" != *nowhere* && "$OUT" != *--bad* ]]; check "root's own PG* settings do not matter" $?
external "CE_POSTGRES_PORT=5999;"; [[ $RC == 1 && "$OUT" == *"127.0.0.1, port 5999"* && "$OUT" == *"refused"* && "$OUT" != *'p$a#s'* ]]; check "no connection: refused with the reason, without the password" $?
external "CE_POSTGRES_HOST='';"; [[ $RC == 0 && "$OUT" != *ERR* ]]; check "placeholders are no connection to check" $?
external "CE_POSTGRES=local CE_POSTGRES_PORT=1;"; [[ $RC == 0 && -z "$OUT" ]]; check "nothing to do for a local one" $?
fake apt-get <<< 'exit 100'; fake_log >/dev/null
external "postgresql::_tool() { return 1; };"; [[ $RC == 0 && "$OUT" == *"could not be checked"* && "$(fake_log)" == *"install"*"postgresql-client"* ]]; check "no psql, and none to install: a warning" $?
fake dnf <<< 'exit 1'
external "CE_OS_FAMILY=rhel; postgresql::_tool() { return 1; };"; [[ $RC == 0 && "$OUT" == *"could not be checked"* && "$(fake_log)" == *"dnf install"*" postgresql"* ]]; check "the same on RHEL" $?
no_fakes

# ── A server with TLS and a private authority, and a password ──
[[ $have == 1 ]] || need plpgsql
C=/run/ce-test/pki; rm -rf /run/ce-test/pki; mkdir -p $C
(cd $C && openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=private-ca -keyout ca.key -out ca.crt \
  && for n in server clustereye; do openssl req -newkey rsa:2048 -nodes -subj /CN=$n -keyout $n.key -out $n.csr \
       && openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile <(echo subjectAltName=DNS:localhost) -out $n.crt || exit; done) 2>/dev/null
D=/run/ce-test/db
install -o postgres -m 0600 $C/server.key $C/server.crt $C/ca.crt $D/
printf "ssl = on\nssl_cert_file = 'server.crt'\nssl_key_file = 'server.key'\nssl_ca_file = 'ca.crt'\n" >> $D/postgresql.conf
SQL -c "ALTER ROLE clustereye PASSWORD 'geheim'"
hba() { printf 'local all all trust\n%s\n' "$1" > $D/pg_hba.conf; (cd / && runuser -u postgres -- "$DB_BIN/pg_ctl" -D $D reload >/dev/null); sleep 1; }
hba 'hostssl all all 127.0.0.1/32 md5'
tls() { external "CE_POSTGRES_PASSWORD=geheim CE_POSTGRES_SSLMODE=$1; ${2:-}"; } # <sslmode> [<code>]
passed() { [[ $RC == 0 && "$OUT" == *"has what ClusterEye needs"* ]]; }
warned() { [[ $RC == 0 && "$OUT" == *"could not be checked"* && "$OUT" != *geheim* ]]; }
refused() { [[ $RC == 1 && "$OUT" == *"Nothing of ClusterEye was installed or changed"* && "$OUT" != *geheim* ]]; }
rm -rf /etc/clustereye
tls require; passed; check "TLS: require" $?
tls verify-full "CE_POSTGRES_HOST=localhost;"; warned && [[ "$OUT" == *certificate* ]]; check "TLS: an authority that only the API may know is a warning" $?
mkdir -p /root/.postgresql; openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=unrelated -keyout /dev/null -out /root/.postgresql/root.crt 2>/dev/null
HOME=/root tls require; passed; check "TLS: root's own root.crt does not matter" $?
rm -r /root/.postgresql
tls disable; refused && [[ "$OUT" == *pg_hba.conf* ]]; check "TLS: not allowed without it, certain, refused" $?
tls require "CE_POSTGRES_PASSWORD=wrong;"; refused && [[ "$OUT" == *"password authentication failed"* ]]; check "TLS: wrong password refused" $?
for m in prefer allow nonsense; do tls $m; refused && [[ "$OUT" == *"\"$m\""* ]]; check "SSL mode $m, which the API rejects: refused" $?; done
external "CE_POSTGRES_HOST='' CE_POSTGRES_SSLMODE=prefer;"; refused; check "also while the other settings are missing" $?
hba 'hostssl all all 127.0.0.1/32 cert'
tls require; warned; check "TLS: a client certificate that only the API may have is a warning" $?
hba 'hostssl all all 127.0.0.1/32 md5'

# ── The settings that an installed server has ──
install_old 1.6.81 1.6.90
E=/etc/clustereye/secrets.env
setting() { (cd / && runuser -u clustereye -- tee -a $E <<< "$1" > /dev/null); }   # the last one counts
stored() { # [<code>]
  run lib eval "CE_OS_FAMILY=debian CE_POSTGRES=external CE_POSTGRES_OPTIONS=0 CE_POSTGRES_HOST='' CE_POSTGRES_PORT=1 CE_POSTGRES_USER=postgres CE_POSTGRES_PASSWORD='' CE_POSTGRES_SSLMODE=disable; ${1:-} postgresql::choose_mode; postgresql::check_external"
}
setting DB_HOST=localhost; setting DB_PASSWORD=geheim; setting 'DB_SSLMODE="require"'; cp $E "$T/secrets"
stored; passed && cmp -s $E "$T/secrets"; check "installed: checked with the stored settings" $?
setting DB_SSLMODE=verify-full; stored; warned; check "installed: a private authority that secrets.env does not name" $?
install -m 0644 $C/ca.crt /var/lib/clustereye/ca.crt; setting PGSSLROOTCERT=/var/lib/clustereye/ca.crt; stored; passed; check "installed: PGSSLROOTCERT of the API is used" $?
tls verify-full "CE_POSTGRES_HOST=localhost;"; passed; check "also for new settings on the command line" $?
install -m 0600 $C/ca.key /root/secret.crt; setting PGSSLROOTCERT=/root/secret.crt; stored; warned && [[ "$OUT" != *BEGIN* ]]; check "installed: psql reads that file as clustereye, not as root" $?
rm /root/secret.crt; setting PGSSLROOTCERT=/var/lib/clustereye/ca.crt
hba 'hostssl all all 127.0.0.1/32 cert'; install -d -o clustereye -m 0700 /var/lib/clustereye/.postgresql
for f in crt key; do install -o clustereye -m 0600 $C/clustereye.$f /var/lib/clustereye/.postgresql/postgresql.$f; done
stored; passed; check "installed: the API's client certificate is used" $?
hba 'hostssl all all 127.0.0.1/32 md5'
runs='postgresql::_tool() { echo '"$T"'/whoami-psql; };'; printf '#!/bin/sh\nid -un >&2\nexit 1\n' > "$T/whoami-psql"; chmod 0755 "$T/whoami-psql"
stored "$runs"; warned && [[ "$OUT" == *": clustereye"* && "$OUT" != *root* ]]; check "installed: psql never runs as root" $?
setting DB_PASSWORD=wrong; stored; refused; check "installed: a wrong password is refused" $?
setting 'DB_PASSWORD="wr\"ong"'; stored; warned; check "installed: not certain when systemd may read the value differently" $?
for p in 'DB_PASSWORD=" geheim "' "DB_PASSWORD=\"'geheim'\""; do setting "$p"; SQL -c "ALTER ROLE clustereye PASSWORD 'other'"; stored; warned; check "installed: nor with $p" $?; SQL -c "ALTER ROLE clustereye PASSWORD 'geheim'"; done
fake psql < <(printf '%s\n' "echo 'connection to server at \"localhost\" (::1), port 5432 failed: Connection refused' >&2" "echo 'connection to server at \"localhost\" (127.0.0.1), port 5432 failed: FATAL:  sorry, too many clients already' >&2" 'exit 2')
setting DB_PASSWORD=geheim; stored; warned && [[ "$OUT" == *"too many"* ]]; check "one address refuses, another is only busy: a warning" $?
fake psql < <(printf '%s\n' "echo '(::1) failed: Connection refused' >&2" "echo '(127.0.0.1) failed: Connection refused' >&2" 'exit 2'); stored; refused; check "all of them refuse: certain" $?
fake psql < <(printf '%s\n' "echo '(::1) failed: Connection refused' >&2" "echo '(127.0.0.1) failed: FATAL:  password authentication failed' >&2" 'exit 2'); stored; refused; check "one refuses, another rejects the password: certain" $?
no_fakes
setting DB_PASSWORD=; stored; [[ $RC == 0 && "$OUT" == *"was not checked"* ]]; check "installed: no password there, the API may have it from server.yml" $?
setting DB_PASSWORD=CHANGE_ME; stored; [[ $RC == 0 && "$OUT" != *WARN* ]]; check "installed: a placeholder is nothing to check" $?

# ── Local or external ──
setting DB_PORT=5432; setting DB_USER=clustereye; setting DB_NAME=clustereye; setting DB_SSLMODE=disable   # as install.sh writes them
mode() { # <DB_HOST> <--postgres> <its other options given: 0 or 1>
  setting "DB_HOST=$1"; run lib eval "CE_POSTGRES='$2' CE_POSTGRES_OPTIONS=${3:-0} CE_POSTGRES_HOST='' CE_POSTGRES_PASSWORD=''; postgresql::choose_mode; echo \"=\$CE_POSTGRES \$CE_POSTGRES_KEEP\""
}
is() { [[ $RC == 0 && "${OUT##*$'\n'}" == "=$1" ]]; }
bad=0; for h in localhost LOCALHOST 127.0.0.1 127.0.1.1 ::1 '"localhost"' "'127.0.0.1'" ' localhost ' '"::1" ' /var/run/postgresql '' CHANGE_ME '"CHANGE_ME"'; do
  mode "$h" ""; is "local 0" && [[ "$OUT" != *INFO* ]] || { bad=1; echo "      $h"; }
  mode "$h" local; is "local 0" || { bad=1; echo "      $h, local"; }
done; check "this host by any name, empty or a placeholder: local as before" $bad
bad=0; for h in db.example.com '"db.example.com"' 10.0.0.5 2001:db8::1 localhost.example.com; do
  mode "$h" ""; is "external 1" && [[ "$OUT" == *INFO*external* ]] || { bad=1; echo "      $h"; }
  mode "$h" external; is "external 1" || { bad=1; echo "      $h, external"; }
  mode "$h" local; [[ $RC == 1 && "$OUT" == *"Nothing was changed"* ]] || { bad=1; echo "      $h, local"; }
done; check "another host: stays external, and local is refused" $bad
while read -r k v ours; do
  setting "$k=$v"
  for h in localhost 127.0.0.1; do
    mode $h ""; is "external 1" && [[ "$OUT" == *INFO*external*"$h"* ]]; check "$h, but $k=$v: not set up by install.sh, stays external" $?
    mode $h local; [[ $RC == 1 && "$OUT" == *"did not set up here"*"Nothing was changed"* ]]; check "and --postgres=local is refused" $?
  done
  setting "$k="; mode localhost ""; is "local 0"; check "cut off before $k was written: local" $?
  setting "$k=$ours"
done <<< 'DB_PORT 6432 5432
DB_USER ce_app clustereye
DB_NAME other clustereye
DB_SSLMODE require disable'
mode localhost ""; is "local 0"; check "and with what install.sh writes it is local" $?
cp $E "$T/keep"; chown root:root $E; chmod 0600 $E; state > "$T/before"; mode2() { run lib eval "CE_POSTGRES=''; postgresql::choose_mode"; }; mode2
[[ $RC == 1 && "$OUT" == *"chown -h clustereye:clustereye /etc/clustereye $E"*"nothing was changed"* && "$OUT" != *useradd* ]] && state | cmp -s "$T/before" -; check "secrets.env of root's: refused with the command that corrects it" $?
run bash -c "$(sed -n 's/.*ERR\][ ]*\(chown.*\)/\1/p' <<< "$OUT")"; mode2; [[ $RC == 0 ]]; check "which does" $?
fake getent <<< 'exit 2'; fake runuser <<< 'echo "runuser: user clustereye does not exist" >&2; exit 1'; mode2; no_fakes
[[ $RC == 1 && "$OUT" == *"useradd --system"*"chown -h"* ]]; check "restored on a new server without the user: the command for that, too" $?
cp "$T/keep" $E; chown clustereye:clustereye $E
mode localhost external; is "external 1"; check "--postgres=external keeps settings that name this host" $?
mode CHANGE_ME external; is "external 0"; check "placeholders are not kept" $?
mode db.example.com external 1; [[ $RC == 1 && "$OUT" == *"give both"* ]]; check "a part of new settings: refused" $?
mode db.example.com typo; [[ $RC == 1 && "$OUT" == *"Invalid --postgres"* ]]; check "an unknown mode: refused at once" $?
mode $'db\e[31m.example.com' ""; [[ "$OUT" != *$'\e'* ]]; check "what clustereye wrote there cannot control root's terminal" $?
mv $E $E.x; mkfifo $E; run lib eval "CE_POSTGRES=''; postgresql::choose_mode; echo \"=\$CE_POSTGRES\""; is local; check "not a file: as without one" $?; rm $E
run lib eval "CE_POSTGRES=''; postgresql::choose_mode; echo \"=\$CE_POSTGRES \$CE_POSTGRES_KEEP\""; is "local 0"; check "a first installation is local" $?
mv $E.x $E

setting DB_NAME=other; mode db.example.com ""; is "external 1" && [[ "$OUT" == *WARN*"DB_NAME=other"*'always uses the database "clustereye"'* ]]; check "another name in DB_NAME: a warning" $?
mode db.example.com external; is "external 1" && [[ "$OUT" == *WARN*DB_NAME* ]]; check "also with --postgres=external" $?
setting DB_NAME=clustereye; mode db.example.com ""; [[ "$OUT" != *WARN* ]]; check "and none for clustereye" $?

# ── The API's unit ──
unit() { run lib eval "verify::start_api() { :; }; CE_INFLUXDB=local; $1 systemd::install"; OUT=$(grep -E '^(After|Requires|Wants)=' /etc/systemd/system/clustereye-api.service); }
unit 'CE_POSTGRES=local CE_PG_SERVICE=postgresql-16;'; [[ "$OUT" == $'After=network-online.target postgresql-16.service influxdb.service\nWants=network-online.target' ]]; check "RHEL: the API starts after postgresql-16" $?
unit 'CE_POSTGRES=local CE_PG_SERVICE=postgresql;'; [[ "$OUT" == *"target postgresql.service influxdb"* ]]; check "Debian: after postgresql" $?
unit 'CE_POSTGRES=external;'; [[ "$OUT" == *"target influxdb.service"* ]]; check "external: after none" $?
finish
