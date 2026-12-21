#!/usr/bin/env bash
# Curl-mode UI download: staged in web.new, checked, then swapped in.
source /repo/scripts/test-upgrade/helpers.sh
install_old 1.6.81 1.6.90
start_site; publish 1.6.82 1.6.91
WEB=/usr/share/clustereye/web
TGZ=$SITE/downloads/ui/v1.6.91/clustereye.tar.gz
export CE_UI_VERSION=1.6.91
intact() { [[ "$(cat $WEB/index.html)" == *1.6.90* && -f $WEB/config.js ]]; }

run lib download::_stage_ui
[[ $RC == 0 && "$(cat $WEB.new/index.html)" == *1.6.91* ]] && intact; check "stage_ui fills web.new only" $?
run lib download::_install_staged_ui
[[ $RC == 0 && "$(cat $WEB/index.html)" == *1.6.91* && ! -e $WEB.new && ! -e $WEB.old && "$(stat -c '%U %a' $WEB)" == "root 755" ]]
check "install_staged_ui swaps it in" $?
[[ ! -e $WEB/assets/app-1.6.90.js ]]; check "no file of the old UI remains" $?

install_old 1.6.81 1.6.90
cp "$TGZ" "$T/tgz"; fake_ui 6.6.6 "$TGZ"
run lib download::_stage_ui
[[ $RC == 1 && "$OUT" == *"Checksum mismatch"* && ! -e $WEB.new ]] && intact; check "tarball not matching its .sha256 refused" $?
echo api=old > "$T/record"; CE_API_VERSION=1.6.82 CE_VERSIONS_FILE="$T/record" run lib download::fetch
[[ $RC == 1 && "$(served_api)" == *1.6.81* && -f "$T/record" ]] && intact && cmp -s <(fake_api 1.6.81) /usr/local/bin/clustereye-api; check "install.sh then keeps the old API and its record as well" $?
mv "$TGZ.sha256" "$T/sidecar"; cp "$T/tgz" "$TGZ"
run lib download::_stage_ui; [[ $RC == 0 && "$OUT" == *WARN*"No checksum"* ]]; check "tarball without a .sha256 (404) accepted, with a warning" $?
echo "<html>login</html>" > "$TGZ.sha256"
run lib download::_stage_ui; [[ $RC == 1 ]] && intact; check "malformed .sha256 refused" $?
: > "$TGZ.sha256"
run lib download::_stage_ui; [[ $RC == 1 ]]; check "empty .sha256 refused" $?
echo 503 > "$T/sidecar-status"
run lib download::_stage_ui; [[ $RC == 1 && "$OUT" == *"HTTP 503"* ]] && intact; check "server error on the .sha256 refused" $?
echo drop > "$T/sidecar-status"
run lib download::_stage_ui; [[ $RC == 1 && "$OUT" != *"Command failed"* ]] && intact; check "broken connection on the .sha256 refused" $?
rm /run/ce-test/sidecar-status "$TGZ.sha256"
mv "$TGZ" "$T/tgz"; run lib download::_stage_ui
[[ $RC == 1 ]] && intact; check "failed download leaves the installed UI in place" $?

# API download: the uncompressed fallback of old releases.
A=$SITE/downloads/api/v1.6.82
gzip -dk "$A/clustereye-api.gz"; mv "$A/clustereye-api.gz" "$T/gz"
export CE_API_VERSION=1.6.82
run lib download::_stage_api; [[ $RC == 0 && "$OUT" == *WARN*uncompressed* && "$OUT" != *"and verified"* ]]; check "uncompressed API fallback says so" $?
echo tampered >> "$A/clustereye-api"
run lib download::_stage_api; [[ $RC == 1 && ! -e /usr/local/bin/clustereye-api.new ]]; check "and is checked against its .sha256" $?
mv "$A/clustereye-api.sha256" "$T/api-sum"
run lib download::_stage_api; [[ $RC == 0 && "$OUT" == *"No checksum"* && "$OUT" != *"and verified"* ]]; check "without a .sha256: warns, does not claim to have verified" $?
finish
