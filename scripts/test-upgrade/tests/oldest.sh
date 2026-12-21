#!/usr/bin/env bash
# The first layout of the standalone installer (fixtures/oldest are its templates):
# HSTS in the main nginx file, no file with security headers, an absolute API_URL
# in config.js, no versions marker, no version.json, and an API binary that does
# not tell its version in the file.
source /repo/scripts/test-upgrade/helpers.sh
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
start_site; publish 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1
OLD=$REPO/scripts/test-upgrade/fixtures/oldest CONF=/etc/nginx/conf.d/clustereye.conf WEB=/usr/share/clustereye/web
oldest() { # <port> <port without TLS, or none>
  install_old 1.6.81 1.6.90
  rm -f /etc/clustereye/nginx-security-headers.inc /etc/clustereye/installed-versions $WEB/version.json
  sed -i '/buildinfo.Version/d' /usr/local/bin/clustereye-api
  cp "$OLD/nginx-locations.inc" /etc/clustereye/nginx-locations.inc; cp "$OLD/clustereye-api.service" /etc/systemd/system/
  local hsts='# HSTS disabled (--http-port enabled)' suffix=""
  if [[ $2 == none ]]; then hsts='add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;'; fi
  if [[ $1 != 443 ]]; then suffix=":$1"; fi
  { CE_PORT=$1 CE_LISTEN_V6_SSL="" CE_HSTS_HEADER="$hsts" envsubst '$CE_PORT $CE_HSTS_HEADER $CE_LISTEN_V6_SSL' < "$OLD/nginx.conf"
    [[ $2 == none ]] || CE_HTTP_PORT=$2 CE_LISTEN_V6_HTTP="" envsubst '$CE_HTTP_PORT $CE_LISTEN_V6_HTTP' < "$OLD/nginx-http-block.conf"; } > $CONF
  CE_DISPLAY_HOST=ce.example.com CE_PORT_SUFFIX=$suffix CE_UI_VERSION=1.6.90 envsubst '$CE_DISPLAY_HOST $CE_PORT_SUFFIX $CE_UI_VERSION' < "$OLD/config.js.tmpl" > $WEB/config.js
  systemctl restart clustereye-api; systemctl restart nginx
  wait_http http://127.0.0.1:8080/health && wait_http "https://127.0.0.1:$1/" && grep -q 'API_URL: *.https://ce.example.com' $WEB/config.js || { echo "oldest: the server did not start" >&2; /usr/sbin/nginx -t; exit 99; }
  : > "$T/systemctl.log"; state > "$T/before"
}
same() { state | diff "$T/before" - > "$T/diff" || { OUT+=$'\n'"$(cat "$T/diff")"; return 1; }; }
served() { [[ "$(/usr/bin/curl -fsk "https://127.0.0.1:$1/version.json")" == *'"1.6.91"'* && "$(served_api)" == *1.6.82* ]]; }
listens() { grep -oE '^ *listen [^;]*' $CONF | awk '{ print $2 }' | tr '\n' ' '; }
for ports in '443 80' '8443 none' '8443 8081'; do
  read -r https http <<< "$ports"; want="$https "; if [[ $http != none ]]; then want+="$http "; fi
  oldest "$https" "$http"; run bash "$PKG/upgrade.sh" --no-backup
  [[ $RC == 0 && "$(marker)" == "api=1.6.82 ui=1.6.91 " && "$(phase) $(exit_code)" == "done 0" && "$(listens)" == "$want" ]] && served "$https"; check "$ports: upgrade" $?
  headers=$(/usr/bin/curl -fskI "https://127.0.0.1:$https/"); n=$(grep -ci '^strict-transport-security' <<< "$headers"); OUT+=$'\n'"$headers"
  if [[ $http == 8081 ]]; then [[ $n == 0 ]]; else [[ $n == 1 ]]; fi; check "$ports: HSTS once, and not where it would break the port without TLS" $?
  ! compgen -G '/etc/clustereye/nginx-*.inc' > /dev/null && [[ ! -e /etc/clustereye/tls ]] && grep -q 'Installed for https://ce.example.com' $WEB/config.js && ! grep -q 'API_URL: *.https' $WEB/config.js; check "$ports: the old files are gone, and config.js has no absolute address" $?
  oldest "$https" "$http"; api_behaviour crash 1.6.82; run bash "$PKG/upgrade.sh" --no-backup
  [[ $RC == 3 && "$(phase) $(exit_code)" == "rolled_back 3" ]] && same; check "$ports: a failed upgrade puts every file back" $?
  wait_http "https://127.0.0.1:$https/" && [[ "$(served_api)" == *1.6.81* ]]; check "$ports: and it runs" $?
done
oldest 443 80; run bash -c 'curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | bash -s -- --yes'; [[ $RC == 0 ]] && served 443; check "with internet: upgrade" $?
finish
