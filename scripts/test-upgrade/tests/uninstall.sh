#!/usr/bin/env bash
# dirs.sh and uninstall.sh know the new directories.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
run lib dirs::ensure
[[ $RC == 0 && "$(stat -c '%U:%G %a' /var/lib/clustereye-upgrade)" == "root:root 755" ]]; check "dirs::ensure creates the state directory" $?
CE_PORT=443 CE_HTTP_PORT=80 lib eval "tls::migrate; nginx::refresh; tls::remove_legacy" >/dev/null 2>&1
echo x > /var/lib/clustereye-upgrade/installed-versions
run bash "$SRC/uninstall.sh" --yes-i-mean-it
[[ $RC == 0 && "$(find /etc/nginx/clustereye -type f | sort | tr '\n' ' ')" == "/etc/nginx/clustereye/tls/server.crt /etc/nginx/clustereye/tls/server.key " && -e /var/lib/clustereye-upgrade/installed-versions && -e /etc/clustereye/secrets.env ]]
check "uninstall removes the nginx includes, keeps the state and the certificate" $?
/usr/sbin/nginx -t 2>/dev/null; check "nginx configuration still valid" $?
run bash "$SRC/uninstall.sh" --purge --yes-i-mean-it
[[ $RC == 0 && ! -e /var/lib/clustereye-upgrade && ! -e /etc/clustereye && ! -e /etc/nginx/clustereye ]]; check "--purge removes the state and the certificate as well" $?
finish
