#!/usr/bin/env bash
# What install.sh does about SELinux and which ClickHouse it picks, with fakes:
# there is no SELinux in a container. Whether the boolean is enough, and the
# labels are right, only a real server can show.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
CONF=/etc/nginx/conf.d/clustereye.conf
RELAY='setsebool -P httpd_can_network_relay 1'
selinux() { # <state> <relay> <connect> [<exit code of setsebool>]
  no_fakes; fake_log >/dev/null
  fake getenforce <<< "echo $1"
  echo "$2" > "$T/httpd_can_network_relay"; echo "$3" > "$T/httpd_can_network_connect"
  fake getsebool <<< "echo \"\$1 --> \$(cat $T/\$1)\""
  fake setsebool <<< "[[ ${4:-0} == 0 ]] || { echo 'Could not change active booleans' >&2; exit ${4:-0}; }; echo on > $T/\$2"
  fake restorecon < /dev/null
}
ACTIVE=/var/lib/selinux/targeted/active
permanent() { mkdir -p $ACTIVE; printf '# auto-generated\n\n%s\n' "$1" > $ACTIVE/booleans.local; }
allow() { run lib nginx::_allow_api; LOG=$(fake_log); }
was_set() { [[ "$LOG" == *"$RELAY"* ]]; }

permanent httpd_can_network_relay=1
mv $CONF "$T/conf"   # a first installation
selinux Enforcing off off; allow; [[ $RC == 0 && "$OUT" == *"$RELAY"* ]] && was_set; check "enforcing: set for good, and told" $?
[[ "$LOG" != *"httpd_can_network_connect 1"* ]]; check "and not the wider boolean" $?
selinux Permissive off off; allow; was_set; check "permissive: set as well, it may be enforced later" $?
selinux Enforcing on off; allow; [[ $RC == 0 && -z "$OUT" ]] && ! was_set; check "already on: nothing" $?
selinux Enforcing off on; allow; [[ $RC == 0 && -z "$OUT" && "$LOG" != *setsebool* && "$(cat "$T/httpd_can_network_connect")" == on ]]; check "the wider one set by the admin: nothing, and it stays" $?
permanent httpd_can_network_connect=1; selinux Enforcing off on; allow; [[ $RC == 0 && -z "$OUT" ]]; check "nor when it is permanent" $?
permanent httpd_can_network_connect=0; allow; [[ $RC == 0 && "$OUT" == *WARN*"reboot"*"$RELAY"* ]] && ! was_set; check "on, but only until a reboot: says so" $?
rm $ACTIVE/booleans.local; allow; [[ "$OUT" == *WARN*"reboot"* ]]; check "the same on a server without any permanent one" $?
rmdir $ACTIVE; allow; [[ $RC == 0 && -z "$OUT" ]]; check "not known: nothing" $?
selinux Disabled off off; allow; [[ $RC == 0 && -z "$OUT" ]] && ! was_set; check "disabled: nothing" $?
no_fakes; allow; [[ $RC == 0 && -z "$OUT" ]]; check "no SELinux at all: nothing" $?
selinux Enforcing off off 1; allow; [[ $RC == 0 && "$OUT" == *WARN* && "$OUT" == *"Could not change active booleans"* && "$OUT" == *"$RELAY"* ]]; check "cannot be set: says so, with the command" $?
mv "$T/conf" $CONF

# A server that works with the boolean off, through a policy of the admin's own.
selinux Enforcing off off; allow; [[ $RC == 0 && -z "$OUT" ]] && ! was_set; check "nginx reaches the API anyway: nothing" $?
sed 's/127.0.0.1:50051/127.0.0.1:50050/' $CONF > "$T/conf"; cp $CONF "$T/conf.keep"; cp "$T/conf" $CONF; systemctl restart nginx
selinux Enforcing off off; allow; was_set; check "but only for API calls, not for agents: set" $?

# ── In the checks at the end ──
checked() { CE_API_VERSION=1.6.81 CE_UI_VERSION=1.6.90 CE_VERIFY_LIMIT=2 CE_VERIFY_SCHEMA_LIMIT=2 run lib eval 'verify::wait || { echo "reason: $VERIFY_REASON"; exit 1; }'; }
selinux Enforcing off off; checked; [[ $RC == 1 && "$OUT" == *"reason: "*SELinux*"$RELAY"* ]]; check "nginx blocked: the reason names SELinux and the command" $?
selinux Enforcing on off; checked; [[ $RC == 1 && "$OUT" == *"reason: "* && "$OUT" != *SELinux* ]]; check "not when the boolean is on" $?
selinux Permissive off off; checked; [[ $RC == 1 && "$OUT" == *"reason: "* && "$OUT" != *SELinux* ]]; check "nor when SELinux only logs" $?
cp "$T/conf.keep" $CONF; systemctl restart nginx; checked; [[ $RC == 0 ]]; check "nothing blocked: passes" $?

# ── Upgrades do not judge it ──
cp "$T/conf" $CONF; systemctl restart nginx; selinux Enforcing off off
CE_VERIFY_LIMIT=3 run lib verify::upgrade 1.6.81 1.6.90; [[ $RC == 0 ]]; check "an upgrade does not fail for calls that nginx cannot pass on" $?
[[ "$(fake_log)" != *setsebool* ]] && ! grep -q 'sebool\|_allow_api\|_restore_labels' "$SRC/upgrade.sh"; check "nor change SELinux" $?
cp "$T/conf.keep" $CONF; systemctl restart nginx

# ── Labels ──
selinux Enforcing on off; run lib nginx::_restore_labels; LOG=$(fake_log)
[[ $RC == 0 && "$LOG" == *$'restorecon /etc/nginx\n'* && "$LOG" == *"restorecon -R /etc/nginx/clustereye"* ]]; check "the folder made before nginx was installed gets its label" $?
selinux Disabled off off; run lib nginx::_restore_labels; [[ $RC == 0 && "$(fake_log)" != *"restorecon "* ]]; check "not without SELinux" $?
selinux Enforcing on off; fake restorecon <<< 'exit 1'; run lib nginx::_restore_labels; [[ $RC == 0 && "$OUT" == *WARN* ]]; check "a failure is only a warning" $?
selinux Enforcing off off; run lib eval 'CE_PORT=443 CE_HTTP_PORT=80 CE_OS_FAMILY=debian; nginx::_enable_and_reload() { echo STARTED >> '"$T"'/fake.log; }; nginx::setup'
[[ $RC == 0 && "$(fake_log | grep -oE 'restorecon -R|STARTED' | tr '\n' ' ')" == "restorecon -R STARTED " ]]; check "nginx::setup does it after writing the files, before nginx starts" $?

# ── uninstall.sh ──
selinux Enforcing on off; run bash "$SRC/uninstall.sh" --yes-i-mean-it
[[ $RC == 0 && "$OUT" == *"setsebool -P httpd_can_network_relay 0"* && "$(fake_log)" != *setsebool* ]]; check "uninstall leaves the boolean, and says so" $?
selinux Enforcing off on; run bash "$SRC/uninstall.sh" --yes-i-mean-it; [[ $RC == 0 && "$OUT" != *httpd_can* ]]; check "nothing about one that is off" $?
no_fakes; run bash "$SRC/uninstall.sh" --yes-i-mean-it; [[ $RC == 0 && "$OUT" != *SELinux* ]]; check "nor without SELinux" $?

# ── ClickHouse: the newest patch. In the form and order of the real "dnf list" ──
fake dnf <<'X'
[[ "$*" == *list* ]] || exit 0
echo "Available Packages"
for v in 23.8.2.7 24.8.1.2684 24.8.9.95 24.8.10.5 24.8.14.39 24.9.1.3278 25.24.8.1; do
  for a in aarch64 x86_64; do echo "clickhouse-server.$a    $v-1    clickhouse"; done
done
X
fake rpm <<< 'exit 1'; mkdir -p /etc/yum.repos.d; fake_log >/dev/null
run lib eval 'CE_OS_FAMILY=rhel; clickhouse::_ensure_package_installed'
OUT=$(fake_log); [[ "$OUT" == *"dnf install -y -q clickhouse-server-24.8.14.39-1 clickhouse-client-24.8.14.39-1 clickhouse-common-static-24.8.14.39-1"* ]]; check "RHEL installs the newest 24.8 patch" $?
rm -f /etc/yum.repos.d/clickhouse.repo; no_fakes

# ── nginx: RHEL 8 offers several and takes the oldest, 1.14, by itself ──
stream() { # <lines of "dnf module list nginx">
  fake dnf <<X
[[ "\$*" == *"module list"* ]] || exit 0
printf '%s\n' "Rocky Linux 8 - AppStream" "Name  Stream   Profiles   Summary" $1 "" "Hint: [d]efault, [e]nabled, [x]disabled, [i]nstalled"
X
  fake_log >/dev/null; run lib eval 'command() { return 1; }; CE_OS_FAMILY=rhel; nginx::_install_package'; OUT=$(fake_log)
}
mkdir -p /var/lib/clustereye
stream "'nginx 1.14 [d] common [d] nginx webserver' 'nginx 1.9      common [d] nginx webserver' 'nginx 1.24     common [d] nginx webserver' 'nginx 1.22     common [d] nginx webserver'"
[[ "$OUT" == *$'module enable nginx:1.24\ndnf install -y -q nginx' ]]; check "RHEL 8: the newest stream instead of 1.14" $?
stream "'nginx 1.14 [d][e] common [d] nginx webserver' 'nginx 1.24     common [d] nginx webserver'"; [[ "$OUT" == *"install -y -q nginx"* && "$OUT" != *enable* ]]; check "a stream that the admin enabled stays" $?
stream "'nginx 1.14 [d] common [d] nginx webserver' 'nginx 1.20 [e] common [d] nginx webserver'"; [[ "$OUT" == *"install -y -q nginx"* && "$OUT" != *enable* ]]; check "also a newer one" $?
stream "'nginx 1.14 [d][x] common [d] nginx webserver' 'nginx 1.24 [x] common [d] nginx webserver'"; [[ "$OUT" == *"install -y -q nginx"* && "$OUT" != *enable* ]]; check "a module that the admin disabled, for other packages, stays disabled" $?
stream "'nginx 1.22     common [d] nginx webserver' 'nginx 1.26     common [d] nginx webserver'"; [[ "$OUT" == *"install -y -q nginx"* && "$OUT" != *enable* ]]; check "RHEL 9 has a new enough one without a stream" $?
no_fakes
finish
