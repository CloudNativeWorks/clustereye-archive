#!/usr/bin/env bash
# The automatic updates of a new Ubuntu hold apt's locks: install.sh waits for
# them, says so, and never ends them. apt-get itself is a fake.
source /repo/scripts/test-upgrade/helpers.sh
LOCK=/var/lib/dpkg/lock-frontend LISTS=/var/lib/apt/lists/lock
mkdir -p /var/lib/dpkg /var/lib/apt/lists; touch $LOCK $LISTS
cat > "$T/unattended-upgr" <<'X2'
#!/usr/bin/python3
import fcntl, sys, time
f = open(sys.argv[1], "w"); fcntl.lockf(f, fcntl.LOCK_EX); open(sys.argv[3], "w").close(); time.sleep(float(sys.argv[2]))
X2
chmod 0755 "$T/unattended-upgr"
hold() { rm -f "$T/held"; "$T/unattended-upgr" "$1" "$2" "$T/held" & holder=$!; until [[ -e "$T/held" ]]; do sleep 0.05; done; } # <lock> <seconds>
export CE_OS_FAMILY=debian
pre() { run lib eval 'source "$CE_SCRIPT_DIR/lib/preflight.sh"; '"$1"; }
fake dpkg < /dev/null; fake apt-get < /dev/null

pre preflight::wait_for_apt; [[ $RC == 0 && "$OUT" != *"in use"* ]]; check "nobody has the lock: no waiting" $?
for l in $LOCK $LISTS; do
  hold $l 5; SECONDS=0; CE_APT_LOCK_TELL=2 pre preflight::wait_for_apt
  [[ $RC == 0 && $SECONDS -ge 3 && "$OUT" == *"in use by "*"(process $holder)"*"up to 15 minutes"*"Still waiting (0 min)"*"free again"* ]]; check "$l: waits, says for whom, and again later" $?
done
[[ "$OUT" == *unattended-upgr* ]]; check "with its name" $?
exec 7< $LOCK; pre preflight::wait_for_apt; exec 7<&-; [[ $RC == 0 && "$OUT" != *"in use"* ]]; check "only open, not locked: no waiting" $?
hold $LOCK 60; CE_APT_LOCK_LIMIT=3 pre preflight::wait_for_apt
[[ $RC == 1 && "$OUT" == *"still in use by"*"$holder"*"same command again"* ]] && kill -0 $holder; check "too long: stops with the reason, and the updates go on" $?; kill $holder

# ── Every call of apt ──
install_it() { pre 'apt::install foo bar; echo installed'; LOG=$(fake_log | grep '^apt-get'); }
fake_log > /dev/null; install_it; [[ $RC == 0 && "$OUT" == installed && "$LOG" == "apt-get -o DPkg::Lock::Timeout="[1-9]*" install -y -qq foo bar" ]]; check "apt waits for its locks itself as well" $?
hold $LOCK 4; install_it; [[ $RC == 0 && "$OUT" == *"in use by"*installed ]]; check "updates that begin after the first check" $?
# Between our look and apt's: it fails, in any language, and is called again.
fake apt-get <<X2
[[ -e $T/once ]] && exit 0; touch $T/once; echo "E: Could not get lock $LISTS. It is held by process 1 (apt-get)"; exit 100
X2
install_it; [[ $RC == 0 && "$OUT" == installed && "$(wc -l <<< "$LOG")" == 2 ]]; check "another one was quicker: again" $?
fake apt-get <<< "echo 'E: $LOCK kilidi alinamadi'; exit 100"; CE_APT_LOCK_LIMIT=3 install_it; [[ $RC == 1 && "$OUT" == *kilidi* && "$OUT" == *"apt install failed: foo bar"* ]]; check "always: stops after the limit, with apt's message" $?
fake apt-get <<< 'echo "E: Unable to locate package foo"; exit 100'; install_it; [[ $RC == 1 && "$OUT" == *"E: Unable to locate package foo"*"apt install failed"* && "$(wc -l <<< "$LOG")" == 1 ]]; check "another error: apt's own message, at once" $?
fake apt-get <<< '[[ "$*" == *update* ]] || { echo "E: Failed to fetch x  404  Not Found"; exit 100; }'; install_it; [[ $RC == 1 && "$OUT" == *"404"*"after retry"* ]] && grep -q update <<< "$LOG"; check "an outdated package list: read again, then apt's message" $?
fake apt-get <<< 'echo "E: The repository is not signed"; exit 100'
mkdir -p /etc/apt/sources.list.d
pre preflight::refresh_apt; [[ $RC == 0 && "$OUT" == *WARN*"not signed"* ]]; check "preflight: a package list that cannot be read: a warning with apt's message" $?
pre 'command() { return 1; }; curl() { :; }; gpg() { :; }; influxdb::_ensure_package_installed'; [[ $RC == 1 && "$OUT" == *"not signed"*"repos.influxdata.com"* ]]; check "InfluxDB: the same stops, with apt's message" $?
pre 'command() { return 1; }; clickhouse::_fetch_repo_key() { :; }; clickhouse::_ensure_package_installed'; [[ $RC == 1 && "$OUT" == *"not signed"* ]]; check "ClickHouse: the same" $?
# The script of PostgreSQL's repository calls apt-get itself.
d=/usr/share/postgresql-common/pgdg; mkdir -p $d; [[ ! -e $d/apt.postgresql.org.sh ]] || mv $d/apt.postgresql.org.sh "$T/pgdg"
printf '#!/bin/bash\ncat "$APT_CONFIG"; echo "E: no such release"; exit 1\n' > $d/apt.postgresql.org.sh; chmod 0755 $d/apt.postgresql.org.sh; fake apt-get < /dev/null
hold $LOCK 4
pre 'eval "$(declare -f postgresql::_add_pgdg_debian | sed "s/codename=\$(.*/codename=noble;/")"; postgresql::_add_pgdg_debian'
[[ $RC == 1 && "$OUT" == *"in use by"*'DPkg::Lock::Timeout "60"'*"no such release"*"setup failed"* ]]; check "PostgreSQL's setup script: waits, has the same limit, and its message is shown" $?
rm $d/apt.postgresql.org.sh; [[ ! -e "$T/pgdg" ]] || mv "$T/pgdg" $d/apt.postgresql.org.sh
no_fakes
OUT=$(grep -rnE '(^|[^:_`#a-z-])apt-get (-|update|install|purge|autoremove)' "$REPO/deploy/standalone" --include='*.sh' | grep -vE 'DPkg::Lock::Timeout|: *#|log::|die |fail '); [[ -z "$OUT" ]]; check "no call of apt-get without the limit" $?
OUT=$(grep -rnE 'systemctl .*(unattended|apt-daily)|(kill|pkill|killall).*(apt|dpkg|unattended)|rm .*/lock' "$REPO/deploy/standalone" --include='*.sh'); [[ -z "$OUT" ]]; check "nothing stops the automatic updates or removes a lock" $?

# ── uninstall.sh ──
fake apt-get <<< "echo 'E: Could not get lock $LOCK'; exit 100"; fake_log > /dev/null; run bash "$SRC/uninstall.sh" --purge-clickhouse --yes-i-mean-it
[[ $RC == 0 && "$OUT" == *"Could not get lock"* && "$(fake_log)" == *"-o DPkg::Lock::Timeout=900 purge"* ]] || ! type -P dpkg > /dev/null; check "uninstall waits as well, and says when it could not" $?
no_fakes
finish
