#!/usr/bin/env bash
# upgrade.sh as today: curl | sudo bash, against the local archive site.
source /repo/scripts/test-upgrade/helpers.sh
start_site; publish 1.6.82 1.6.91
piped() { curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- "$@"; }
stopped() { grep -q '^stop clustereye-api' "$T/systemctl.log"; }

install_old 1.6.81 1.6.90
run piped
[[ $RC == 2 && "$OUT" == *"Installed:        api 1.6.81, ui 1.6.90"* ]] && ! stopped; check "no flags: shows versions, exit 2" $?

run piped --yes
[[ $RC == 0 && "$OUT" == *"Upgrade complete"* ]] && ! grep -E '\[(WARN|ERR)\]' <<< "$OUT"; check "--yes upgrades both, every library fetched" $?
wait_http http://127.0.0.1:8080/version
[[ "$(served_api)" == *1.6.82* && "$(served_ui)" == *1.6.91* ]]; check "new versions served" $?
grep -q "VERSION: '1.6.91'" /usr/share/clustereye/web/config.js && grep -q 'https://ce.example.com' /usr/share/clustereye/web/config.js
check "config.js keeps the installed domain" $?
! compgen -G '/etc/clustereye/nginx-*.inc' >/dev/null && ! grep -q '/etc/clustereye/nginx' /etc/nginx/conf.d/clustereye.conf
check "no include left under /etc/clustereye" $?
[[ "$(cat /var/lib/clustereye-upgrade/installed-versions)" == $'api=1.6.82\nui=1.6.91' ]]; check "marker written to the new path" $?
[[ ! -e /etc/clustereye/tls && -s /etc/clustereye/tls-MOVED.txt ]] && cmp -s "$T/tls.key" /etc/nginx/clustereye/tls/server.key \
  && grep -q 'ssl_certificate_key /etc/nginx/clustereye/tls/server.key;' /etc/nginx/conf.d/clustereye.conf
check "certificate moved, a note left at the old place" $?
[[ "$(ls -A /etc/nginx/clustereye/tls | sort | tr '\n' ' ')" == "server.crt server.key " ]]; check "no marker left after a full upgrade" $?

install_old 1.6.81 1.6.90
run piped --api-version=1.6.82
[[ $RC == 0 && "$(served_ui)" == *1.6.90* && "$(cat /var/lib/clustereye-upgrade/installed-versions)" == $'api=1.6.82\nui=1.6.90' ]]
check "--api-version only: UI untouched" $?
install_old 1.6.81 1.6.90
run piped --ui-version=1.6.91
[[ $RC == 0 && "$(served_ui)" == *1.6.91* && ! -e /etc/clustereye/tls ]] && ! stopped; check "--ui-version only: API never stopped, certificate moved" $?

install_old 1.6.81 1.6.90
cp "$SITE/downloads/ui/v1.6.91/clustereye.tar.gz" "$T/tgz"
fake_ui 6.6.6 "$SITE/downloads/ui/v1.6.91/clustereye.tar.gz"
run piped --yes
[[ $RC != 0 && "$OUT" == *"Checksum mismatch"* && "$(served_ui)" == *1.6.90* && "$(served_api)" == *1.6.81* ]] && ! stopped
check "UI checksum mismatch: refused before anything is switched" $?
cp "$T/tgz" "$SITE/downloads/ui/v1.6.91/clustereye.tar.gz"

# A certificate that cannot be used: refused before anything is switched.
for flags in --yes --ui-version=1.6.91; do
  install_old 1.6.81 1.6.90
  chown nobody /etc/clustereye/tls/server.key
  run piped "$flags"
  [[ $RC == 1 && "$OUT" == *"chown root:root /etc/clustereye/tls/server.key"* && "$OUT" != *"Command failed"* && "$(served_ui)" == *1.6.90* \
     && ! -e /etc/nginx/clustereye/tls && -e /etc/clustereye/tls/server.crt ]] && ! stopped
  check "key of another user, $flags: refused, nothing switched" $?
done

# A forged marker in /etc/clustereye must not become the trusted one.
for stamped in yes no; do
  install_old 1.6.81 1.6.90
  [[ $stamped == yes ]] || sed -i '/buildinfo/d' /usr/local/bin/clustereye-api
  runuser -u clustereye -- bash -c 'rm -f /etc/clustereye/installed-versions; printf "api=1.0.0\nui=1.0.0\n" > /etc/clustereye/installed-versions'
  run piped --ui-version=1.6.91
  want=api=1.6.81; [[ $stamped == yes ]] || want=api=unknown
  [[ $RC == 0 && "$(cat /var/lib/clustereye-upgrade/installed-versions)" == "$want"$'\nui=1.6.91' ]]
  check "UI-only run with a forged old marker records $want (stamped binary: $stamped)" $?
done

# Weak JWT key: rewritten as clustereye.
install_old 1.6.81 1.6.90
sed -i 's/^JWT_SECRET_KEY=.*/JWT_SECRET_KEY=weak/' /etc/clustereye/secrets.env
run piped --api-version=1.6.82
[[ $RC == 0 && "$(lib secrets::get JWT_SECRET_KEY)" =~ ^[0-9a-f]{64}$ && "$(lib secrets::get DB_PASSWORD)" == 'p$a#s "x"' \
   && "$(stat -c '%U:%G %a' /etc/clustereye/secrets.env)" == "clustereye:clustereye 600" ]]
check "weak JWT key replaced, other secrets kept" $?
[[ "$OUT" != *"$(lib secrets::get JWT_SECRET_KEY)"* ]]; check "the new key is not printed" $?

install_old 1.6.81 1.6.90
printf 'JWT_SECRET_KEY=weak\n' > /root/target; chmod 0600 /root/target
runuser -u clustereye -- ln -sf /root/target /etc/clustereye/secrets.env
run piped --api-version=1.6.82
[[ $RC == 1 && "$OUT" == *"chown -h"* && "$OUT" != *"Command failed"* && "$(cat /root/target)" == JWT_SECRET_KEY=weak ]] && ! stopped
check "secrets.env linked to a root file: refused, target untouched" $?

# Each script downloads exactly what it sources.
for s in upgrade install; do
  awk '/lib_files=\(/,/\)/' "$SRC/$s.sh" | grep -oE '[a-z]+\.sh' | sort -u > "$T/listed"
  grep -E '^\s*source ' "$SRC/$s.sh" | grep -oE 'lib/[a-z]+\.sh' | cut -d/ -f2 | sort -u > "$T/sourced"
  run diff "$T/listed" "$T/sourced"; [[ $RC == 0 && -s $T/sourced ]]; check "$s.sh downloads every library it sources" $?
done
finish
