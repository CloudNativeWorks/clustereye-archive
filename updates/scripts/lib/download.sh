#!/usr/bin/env bash
# download.sh — Download API binary and UI assets from the public ClusterEye archive
# Source repos (clustereye-api, clustereye) are private; artifacts are mirrored to
# archive.clustereye.com by the archive's pull workflow (update-standalone-artifacts.yml).

# ARCHIVE_BASE_URL can be overridden (tests, mirrors); default is the public archive.
ARCHIVE_BASE_URL="${ARCHIVE_BASE_URL:-https://archive.clustereye.com}"
readonly API_RELEASE_BASE="${ARCHIVE_BASE_URL}/downloads/api"
readonly UI_RELEASE_BASE="${ARCHIVE_BASE_URL}/downloads/ui"
readonly BINARY_DEST="/usr/local/bin/clustereye-api"
readonly FRONTEND_DEST="/usr/share/clustereye/web"
readonly VERSION_PATTERN='^[0-9]+\.[0-9]+\.[0-9]+([.+-][0-9A-Za-z.+-]+)?$'

# Prints the newest published version (bare, no "v") of <api|ui>, read from the
# single-line LATEST file the archive publishes next to the version directories.
# On failure prints a friendly error to stderr, nothing to stdout, and returns 1.
# The body runs in a subshell with the ERR trap cleared, so the installer's
# "Command failed" trap does not add noise around the friendly message; call it
# as $(download::resolve_latest <comp> || :) and treat empty output as failure
# (a bare failing call inside $(...) would still trip the inherited trap).
download::resolve_latest() (
  trap - ERR
  local comp="$1" url out version=""
  url="${ARCHIVE_BASE_URL}/downloads/${comp}/LATEST"
  if out=$(curl -fsSL --connect-timeout 10 --max-time 30 --retry 2 "$url" 2>/dev/null); then
    version=$(printf '%s\n' "$out" | head -n 1 | tr -d '[:space:]')
  fi
  version="${version#v}"
  if [[ ! "$version" =~ $VERSION_PATTERN ]]; then
    echo "[ERR]  could not resolve latest ${comp} version; pass --${comp}-version=<ver> (looked at ${url})" >&2
    return 1
  fi
  printf '%s\n' "$version"
)

# Path of the marker install.sh / upgrade.sh write after a successful run
# (lines "api=<ver>" and "ui=<ver>").
download::_versions_file() {
  if [[ "${CE_TESTING:-}" == 1 && -n "${CE_VERSIONS_FILE:-}" ]]; then
    printf '%s\n' "$CE_VERSIONS_FILE"
  else
    printf '%s\n' "${CE_UPGRADE_DIR}/installed-versions"
  fi
}

# Prints the version of <api|ui> from marker text on stdin, if well formed.
download::_marker_value() {
  local v
  v=$(grep -E "^$1=" | head -n 1 | cut -d= -f2- | tr -d '[:space:]' || true)
  if [[ "$v" =~ $VERSION_PATTERN ]]; then printf '%s' "$v"; fi
}

# Prints the installed version of <api|ui>, or nothing when unknown. Only
# root-owned sources: the marker, then the version stamp in the API binary
# (read, never executed; old releases have none) or the installed config.js.
download::installed_version() {
  local f v="" cfg="${FRONTEND_DEST}/config.js"
  f=$(download::_versions_file)
  if [[ -f "$f" ]]; then v=$(download::_marker_value "$1" < "$f"); fi
  if [[ -z "$v" && "$1" == api ]]; then
    v=$(LC_ALL=C grep -aoE 'buildinfo\.Version=[0-9]+\.[0-9]+\.[0-9]+' "$BINARY_DEST" 2>/dev/null | head -n 1 | cut -d= -f2 || true)
  elif [[ -z "$v" ]]; then
    if [[ "${CE_TESTING:-}" == 1 ]]; then cfg="${CE_WEB_CONFIG:-$cfg}"; fi
    v=$(grep -oP "VERSION:\s*'\K[^']*" "$cfg" 2>/dev/null | head -n 1 || true)
  fi
  if [[ "$v" =~ $VERSION_PATTERN ]]; then printf '%s' "$v"; fi
}

# Prints what the marker of earlier versions says. It lies in /etc/clustereye,
# so the unprivileged user can forge it: show it or use it to refuse, but never
# record it as the installed version.
download::hinted_version() {
  local old=/etc/clustereye/installed-versions text
  [[ -e "$old" ]] || return 0
  text=$(read_as clustereye 4096 10 cat -- "$old" 2>/dev/null) || return 0
  download::_marker_value "$1" <<< "$text"
}

# Records the installed versions: download::write_installed_versions <api> <ui>.
# An empty value is written as "unknown".
download::write_installed_versions() {
  download::prepare_installed_versions "$@" && download::commit_installed_versions
}

# The same in two steps: the second needs no disk space.
download::prepare_installed_versions() {
  local f
  f=$(download::_versions_file)
  install -d -m 0755 "$(dirname "$f")" \
    && printf 'api=%s\nui=%s\n' "${1:-unknown}" "${2:-unknown}" > "${f}.new" \
    && chmod 0644 "${f}.new" && sync -- "${f}.new"
}
download::commit_installed_versions() {
  local f
  f=$(download::_versions_file)
  mv -f "${f}.new" "$f"
}

# True when a binary's stamp says exactly this version: 1.6.8 is not 1.6.82.
# The binary is read, never executed.
download::is_api_version() { # <binary> <version>
  local v="${2//./\\.}"
  LC_ALL=C grep -qaE "buildinfo\.Version=${v//+/\\+}([^0-9A-Za-z.+-]|\$)" "$1"
}

# The same for a UI directory.
download::is_ui_version() { # <directory> <version>
  [[ "$(verify::_version "$(cat "$1/version.json" 2>/dev/null || true)")" == "$2" ]]
}

# Replaces an empty or "latest" CE_API_VERSION / CE_UI_VERSION with the
# resolved latest version. Explicit versions are left alone (no network call).
download::resolve_versions() {
  if [[ -z "${CE_API_VERSION:-}" || "${CE_API_VERSION}" == "latest" ]]; then
    CE_API_VERSION=$(download::resolve_latest api || :)
    [[ -n "$CE_API_VERSION" ]] || return 1
  fi
  if [[ -z "${CE_UI_VERSION:-}" || "${CE_UI_VERSION}" == "latest" ]]; then
    CE_UI_VERSION=$(download::resolve_latest ui || :)
    [[ -n "$CE_UI_VERSION" ]] || return 1
  fi
}

# Decides what upgrade.sh will do from CE_API_VERSION / CE_UI_VERSION /
# CE_ASSUME_YES. A bare run (neither version given) resolves latest, prints
# what is available next to what is installed, and returns 2 unless --yes was
# given, so production is never upgraded by accident. Explicit versions and
# "latest" proceed without --yes. Returns 1 if latest cannot be resolved.
download::plan_upgrade() {
  local bare=0
  if [[ -z "${CE_API_VERSION:-}" && -z "${CE_UI_VERSION:-}" ]]; then
    bare=1
    CE_API_VERSION=latest
    CE_UI_VERSION=latest
  fi
  if [[ "$CE_API_VERSION" == "latest" ]]; then
    CE_API_VERSION=$(download::resolve_latest api || :)
    [[ -n "$CE_API_VERSION" ]] || return 1
  fi
  if [[ "$CE_UI_VERSION" == "latest" ]]; then
    CE_UI_VERSION=$(download::resolve_latest ui || :)
    [[ -n "$CE_UI_VERSION" ]] || return 1
  fi
  if [[ $bare == 1 && "${CE_ASSUME_YES:-0}" != 1 ]]; then
    # The API binary is never executed to find its version.
    local ui_inst="" api_inst=""
    api_inst=$(download::installed_version api)
    ui_inst=$(download::installed_version ui)
    [[ -n "$api_inst" ]] || api_inst=$(download::hinted_version api)
    [[ -n "$ui_inst" ]] || ui_inst=$(download::hinted_version ui)
    echo "Latest available: api ${CE_API_VERSION}, ui ${CE_UI_VERSION}" >&2
    echo "Installed:        api ${api_inst:-unknown}, ui ${ui_inst:-unknown}" >&2
    echo "Nothing was changed. Re-run with --yes to upgrade to these versions, or pass --api-version=<ver> / --ui-version=<ver>." >&2
    return 2
  fi
}

download::fetch() {
  log::step "Downloading ClusterEye artifacts"
  # On every way out, also a signal. Only after a power failure they stay until the
  # next run.
  trap download::_drop_staged EXIT
  # Both first: a download that fails leaves an installed server as it was.
  download::_stage_api
  download::_stage_ui
  # The record of an earlier installation. Until this one is complete, the
  # installed files tell their versions themselves.
  rm -f "$(download::_versions_file)"
  download::_install_staged_api
  download::_install_staged_ui
  trap - EXIT
}

download::_drop_staged() {
  rm -rf -- "${BINARY_DEST}.new" "${FRONTEND_DEST}.new" ${DOWNLOAD_TMP:+"$DOWNLOAD_TMP"}
}

# Verify a downloaded file against a published .sha256 sidecar. Returns 1, with
# the reason printed, unless they match. Older mirrored versions may have no
# sidecar: only a real 404 counts as that.
download::_verify_sha256() {
  local file="$1" sum_url="$2" reply code expected
  reply=$(curl -sSL --retry 2 -w '\n%{http_code}' "$sum_url") \
    || { log::err "Could not download the checksum ${sum_url}"; return 1; }
  code="${reply##*$'\n'}"
  if [[ "$code" == 404 ]]; then
    log::warn "No checksum is published at ${sum_url}; the download was not verified"
    return 0
  fi
  [[ "$code" == 200 ]] || { log::err "Could not download the checksum ${sum_url} (HTTP ${code})"; return 1; }
  expected=$(awk 'NR == 1 { print $1 }' <<< "$reply")
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || { log::err "Malformed checksum at ${sum_url}"; return 1; }
  [[ "$(sha256sum < "$file" | cut -d' ' -f1)" == "$expected" ]] \
    || { log::err "Checksum mismatch: the download does not match ${sum_url}"; return 1; }
}

# Downloads and verifies the API binary to ${BINARY_DEST}.new without touching
# the running binary, so upgrade.sh can fetch before it stops the service.
download::_stage_api() {
  local base="${API_RELEASE_BASE}/v${CE_API_VERSION}"
  log::info "Downloading API binary v${CE_API_VERSION}..."

  # Preferred: gzipped binary. The raw binary exceeds GitHub's 100MB per-file
  # limit and can no longer be mirrored, so newer versions ship only as .gz.
  # Fall back to the plain binary for versions mirrored before that change.
  local workdir
  workdir=$(mktemp -d)
  DOWNLOAD_TMP="$workdir"

  if curl -fL --retry 3 --retry-delay 2 -o "$workdir/clustereye-api.gz" "${base}/clustereye-api.gz"; then
    download::_verify_sha256 "$workdir/clustereye-api.gz" "${base}/clustereye-api.gz.sha256" || {
      rm -rf "$workdir"; die "clustereye-api.gz could not be verified"; }

    if ! gzip -dc "$workdir/clustereye-api.gz" > "${BINARY_DEST}.new"; then
      rm -rf "$workdir"
      die "Failed to decompress API binary"
    fi

    download::_verify_sha256 "${BINARY_DEST}.new" "${base}/clustereye-api.sha256" || {
      rm -f "${BINARY_DEST}.new"; rm -rf "$workdir"; die "clustereye-api could not be verified"; }
  elif curl -fL --retry 3 --retry-delay 2 -o "${BINARY_DEST}.new" "${base}/clustereye-api"; then
    log::warn "clustereye-api.gz could not be downloaded; using the uncompressed binary instead"
    download::_verify_sha256 "${BINARY_DEST}.new" "${base}/clustereye-api.sha256" || {
      rm -f "${BINARY_DEST}.new"; rm -rf "$workdir"; die "clustereye-api could not be verified"; }
  else
    rm -rf "$workdir"
    die "Failed to download API binary from ${base}/clustereye-api[.gz]"
  fi

  rm -rf "$workdir"

  chmod 0755 "${BINARY_DEST}.new"
  # Not "verified": _verify_sha256 warns and accepts when no checksum exists.
  log::ok "API binary v${CE_API_VERSION} downloaded"
}

download::_install_staged_api() {
  mv -f "${BINARY_DEST}.new" "$BINARY_DEST"
  chown root:root "$BINARY_DEST"
  log::ok "API binary installed: $BINARY_DEST (v${CE_API_VERSION})"
}

# Downloads and verifies the UI to ${FRONTEND_DEST}.new without touching the
# installed one, so a failed download leaves the current UI in place.
download::_stage_ui() {
  local url="${UI_RELEASE_BASE}/v${CE_UI_VERSION}/clustereye.tar.gz"
  local workdir
  workdir=$(mktemp -d)
  DOWNLOAD_TMP="$workdir"
  log::info "Downloading UI assets v${CE_UI_VERSION}..."

  if ! curl -fL --retry 3 --retry-delay 2 -o "$workdir/clustereye.tar.gz" "$url"; then
    rm -rf "$workdir"
    die "Failed to download UI assets from $url"
  fi
  download::_verify_sha256 "$workdir/clustereye.tar.gz" "${url}.sha256" || {
    rm -rf "$workdir"; die "clustereye.tar.gz could not be verified"; }

  download::_unpack_ui "$workdir/clustereye.tar.gz"
  rm -rf "$workdir"
  log::ok "UI assets v${CE_UI_VERSION} downloaded"
}

# Unpacks a UI tarball to ${FRONTEND_DEST}.new, replacing an earlier leftover.
download::_unpack_ui() {
  local new="${FRONTEND_DEST}.new"
  rm -rf "$new"
  install -d -m 0755 "$new"
  if ! tar -xzf "$1" -C "$new"; then
    rm -rf "$new"
    die "Failed to extract UI assets"
  fi
  chown -R root:root "$new"
}

# Swaps the staged UI in by renaming; the old one goes back if that fails.
download::_install_staged_ui() {
  local old="${FRONTEND_DEST}.old"
  rm -rf "$old"
  if [[ -e "$FRONTEND_DEST" ]]; then
    mv -T "$FRONTEND_DEST" "$old" || die "Could not move the current UI aside"
  fi
  if ! mv -T "${FRONTEND_DEST}.new" "$FRONTEND_DEST"; then
    if [[ -e "$old" ]]; then mv -T "$old" "$FRONTEND_DEST"; fi
    die "Could not install the new UI"
  fi
  rm -rf "$old"
  log::ok "UI assets installed: $FRONTEND_DEST (v${CE_UI_VERSION})"
}
