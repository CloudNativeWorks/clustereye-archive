#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────
# ClusterEye Standalone Upgrade Script
# Upgrades the API and/or the UI, and puts the previous version back when the
# new one does not work.
#
# From an unpacked update package (manifest.json next to this script); needs no
# internet access, upgrades API and UI, and backs up the database first:
#   sudo ./upgrade.sh
#   sudo ./upgrade.sh --no-backup              # when you have a backup of your own
#
# Finish or undo an upgrade that was cut off, and nothing else (both ways):
#   sudo ./upgrade.sh --recover
#
# From archive.clustereye.com, without a database backup:
#   sudo ./upgrade.sh --yes                    # API + UI to the latest published versions
#   sudo ./upgrade.sh                          # only shows latest vs installed, exits 2
#   sudo ./upgrade.sh --api-version=1.1.254
#   sudo ./upgrade.sh --ui-version=1.1.212
#   sudo ./upgrade.sh --api-version=1.1.254 --ui-version=1.1.212
#
# One-liner:
#   curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh \
#     | sudo bash -s --
#
# Exit codes: 0 done, 1 refused with nothing changed, 2 only showed versions,
# 3 failed and the previous version is back, 4 failed and it is not.
# With --recover: 0 finished or nothing to recover, 3 and 4 as above.
# ─────────────────────────────────────────────────────────────
set -Euo pipefail

# Bootstrap lib/templates from the public archive CDN (Pages) instead of raw.github,
# so the install chain stays on the archive.clustereye.com domain end-to-end.
readonly GITHUB_RAW_BASE="https://archive.clustereye.com/deploy/standalone"

# Empty when the script comes through a pipe. Inside a function BASH_SOURCE would
# name something then, and the current directory be taken for the script's.
readonly CE_SELF="${BASH_SOURCE[0]:-}"

readonly CE_OWN_RUN_ID="${CE_RUN_ID:-}"   # of a run from the UI
CE_API_VERSION=""
CE_UI_VERSION=""
CE_ASSUME_YES=0
CE_NO_BACKUP=0
CE_PACKAGE_MODE=0
CE_RECOVER=0
CE_WORKDIR=""       # downloads of this run
CE_LOCKED=0         # this run holds the upgrade lock
CE_RESULT=""        # "done", "recover_failed", or for --recover "recovered" (the previous version is back) and "nothing"
CE_RECOVER_COMMAND="curl -fsSL ${GITHUB_RAW_BASE}/upgrade.sh | sudo bash -s -- --recover"   # for messages
CE_UNCHANGED="Nothing was changed"
CE_FINISHED=()      # "from" versions and backup of the interrupted upgrade that this run finished
DIE_REASON=""

upgrade::parse_args() {
  local other=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --api-version=*) CE_API_VERSION="${1#*=}" other=1 ;;
      --ui-version=*)  CE_UI_VERSION="${1#*=}" other=1 ;;
      --no-backup)     CE_NO_BACKUP=1 other=1 ;;
      -y|--yes)        CE_ASSUME_YES=1 other=1 ;;
      --recover)       CE_RECOVER=1 ;;
      -h|--help)
        echo "Usage: $0 [--no-backup]                                    (in an unpacked update package)"
        echo "       $0 [--api-version=<ver>] [--ui-version=<ver>] [--yes]   (from archive.clustereye.com)"
        echo "       $0 --recover"
        echo ""
        echo "An update package holds both versions. Its upgrade backs up the database first and does not"
        echo "start without a backup, unless you pass --no-backup because you have your own."
        echo ""
        echo "Without a package and version flag, the latest published versions are shown and nothing is"
        echo "changed until you re-run with --yes (then both API and UI are upgraded to latest)."
        echo "With one flag, only that component is upgraded (use --api-version=latest to pick the newest)."
        echo "Config, secrets, TLS, and databases are preserved."
        echo ""
        echo "--recover finishes or undoes an upgrade that was cut off, or tries again to go back after exit"
        echo "code 4. It never starts an upgrade, and cannot be combined with other options."
        echo ""
        echo "Exit codes: 0 done, 1 refused with nothing changed, 2 only showed versions,"
        echo "3 failed and the previous version is back, 4 failed and it is not."
        echo "With --recover: 0 finished or nothing to recover, 3 and 4 as above."
        exit 0
        ;;
      *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
    shift
  done
  if [[ $CE_RECOVER == 1 && $other == 1 ]]; then
    echo "[ERR]  --recover cannot be combined with other options: it never starts an upgrade" >&2
    exit 1
  fi
}

# ── Bootstrap: download lib files if running via pipe ───────
upgrade::bootstrap() {
  local script_dir="" f
  if [[ -n "$CE_SELF" ]]; then
    script_dir="$(cd "$(dirname "$CE_SELF")" 2>/dev/null && pwd)"
  fi

  if [[ -n "$script_dir" && -f "${script_dir}/manifest.json" ]]; then
    CE_PACKAGE_MODE=1
    if [[ -n "$CE_API_VERSION$CE_UI_VERSION" ]]; then
      echo "[ERR]  This is an update package, which has its own versions: --api-version and --ui-version cannot be used with it" >&2
      exit 1
    fi
    if [[ ! -f "${script_dir}/lib/common.sh" ]]; then
      echo "[ERR]  The update package is incomplete: lib/common.sh is missing" >&2
      exit 1
    fi
  elif [[ $CE_NO_BACKUP == 1 ]]; then
    echo "[ERR]  --no-backup is only for update packages; without one, no backup is made" >&2
    exit 1
  fi

  if [[ -n "$script_dir" && -f "${script_dir}/lib/common.sh" ]]; then
    CE_SCRIPT_DIR="$script_dir"
    # root's own copy of a package is not executable.
    printf -v CE_RECOVER_COMMAND '%q --recover' "${script_dir}/upgrade.sh"
    if [[ -x "${script_dir}/upgrade.sh" ]]; then CE_RECOVER_COMMAND="sudo $CE_RECOVER_COMMAND"; else CE_RECOVER_COMMAND="sudo bash $CE_RECOVER_COMMAND"; fi
    return 0
  fi

  # Running via pipe — download required lib files
  echo "[INFO]  Downloading upgrade dependencies..."
  CE_WORKDIR=$(mktemp -d) || exit 1
  mkdir -p "$CE_WORKDIR/lib" "$CE_WORKDIR/templates"

  local lib_files=(common.sh secrets.sh download.sh verify.sh config.sh tls.sh nginx.sh progress.sh rollback.sh backup.sh helper.sh backup-exclude.txt)
  for f in "${lib_files[@]}"; do
    if ! curl -fsSL "${GITHUB_RAW_BASE}/lib/${f}" -o "$CE_WORKDIR/lib/${f}"; then
      echo "[ERR]  Failed to download lib/${f}" >&2
      exit 1
    fi
  done

  # Every upgrade re-renders config.js and the nginx files (security headers), and
  # installs the upgrade helper.
  local template_files=(config.js.tmpl nginx.conf nginx-http-block.conf nginx-locations.inc nginx-security-headers.inc
    clustereye-upgrade.path clustereye-upgrade.service clustereye-upgrade-recover.service)
  for f in "${template_files[@]}"; do
    if ! curl -fsSL "${GITHUB_RAW_BASE}/templates/${f}" -o "$CE_WORKDIR/templates/${f}"; then
      echo "[ERR]  Failed to download templates/${f}" >&2
      exit 1
    fi
  done

  CE_SCRIPT_DIR="$CE_WORKDIR"
}

# ── Every way out ───────────────────────────────────────────

# While in-progress exists, the previous version is put back, whatever ended the
# run; only kill -9 and a power failure are left to the next run.
upgrade::on_exit() {
  local rc=$?
  trap '' HUP INT TERM
  trap - EXIT ERR
  set +e
  if (( rc > 128 )); then rc=1; fi   # a signal
  if [[ $CE_LOCKED == 1 ]]; then
    DIE_REASON="${DIE_REASON:-the upgrade was interrupted or a command failed}"
    if [[ "$CE_RESULT" == recover_failed ]]; then
      rc=4
    elif rollback::interrupted; then
      log::err "The upgrade did not succeed: ${DIE_REASON}"
      # In a subshell, so that nothing in it can end this function.
      if (rollback::restore "$DIE_REASON"); then rc=3; else rc=4; fi
    elif [[ "$CE_RESULT" != "done" && "$CE_RESULT" != recovered && "$CE_RESULT" != nothing ]]; then
      rc=1
      tls::undo_migrate
      log::err "$CE_UNCHANGED."
      progress::set failed "${CE_UNCHANGED}: ${DIE_REASON}" 1
    fi
    # A restore that ended in the middle could not say so.
    [[ $rc != 4 ]] || CE_RUN_ID=$(rollback::_value "$ROLLBACK_FLAG" run_id)
    if [[ $rc == 4 && "$(progress::_read phase "${CE_UPGRADE_DIR}/status.json")" != failed ]]; then
      progress::set failed "The previous version could not be put back. ClusterEye may be down; see the upgrade's output. Files of the previous version: $ROLLBACK_DIR" 4
    fi
    upgrade::own_end "$rc"
    # After 4 the scripts of the package stay: the next start of the server tries again.
    if [[ "$CE_RESULT" != nothing && $rc != 4 ]]; then
      rm -rf "${CE_UPGRADE_DIR}/package"
      rollback::clean
    fi
  fi
  [[ -z "$CE_WORKDIR" ]] || rm -rf "$CE_WORKDIR"
  exit "$rc"
}

# When upgrade::recover ended a run from the UI, all it reported was about the
# earlier upgrade, under the id of that one. This run needs an end as well.
upgrade::own_end() { # <exit code>
  local CE_RUN_ID="$CE_OWN_RUN_ID" CE_API_VERSION="" CE_UI_VERSION="" CE_FROM_API_VERSION="" CE_FROM_UI_VERSION="" CE_BACKUP_PATH=""
  [[ -n "$CE_RUN_ID" && $CE_RECOVER == 0 && "$(progress::_read run_id "${CE_UPGRADE_DIR}/status.json")" != "$CE_RUN_ID" ]] || return 0
  case "$1" in
    4) progress::set failed "An earlier upgrade was cut off and could not be undone, so this upgrade did not begin. ClusterEye may be down; see the upgrade's output. Files of the previous version: $ROLLBACK_DIR" 4 ;;
    3) progress::set rolled_back "An earlier upgrade was cut off and had to be undone, and this upgrade did not begin: ${DIE_REASON}" ;;
    1) progress::set failed "An earlier upgrade was cut off, and this upgrade did not begin: ${DIE_REASON}" 1 ;;
  esac
}

upgrade::trap_signals() {
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# ── Steps before anything is changed ────────────────────────

# Works on root's own copy: the unpacked package can belong to another user.
upgrade::open_package() {
  local floor
  progress::set verify "Checking the update package"
  CE_SCRIPT_DIR=$(package::import "$CE_SCRIPT_DIR") \
    || { DIE_REASON="the update package was refused"; exit 1; }
  package::validate "$CE_SCRIPT_DIR"
  CE_API_VERSION=$(package::value "$CE_SCRIPT_DIR" api_version)
  CE_UI_VERSION=$(package::value "$CE_SCRIPT_DIR" ui_version)
  upgrade::stop_if_finished
  package::check_newer "$CE_SCRIPT_DIR"
  floor=$(package::value "$CE_SCRIPT_DIR" rollback_floor_api)
  if [[ -n "$CE_FROM_API_VERSION" ]] && package::_older "$CE_FROM_API_VERSION" "$floor"; then
    log::warn "API ${CE_FROM_API_VERSION} is installed. Going back automatically was tested only from API ${floor} on, so it may not work if this upgrade fails"
  fi
}

# Nothing is left to do when the interrupted upgrade was to these versions.
upgrade::stop_if_finished() {
  if [[ ${#CE_FINISHED[@]} -gt 0 && "${CE_API_VERSION:-$CE_FROM_API_VERSION}" == "$CE_FROM_API_VERSION" \
        && "${CE_UI_VERSION:-$CE_FROM_UI_VERSION}" == "$CE_FROM_UI_VERSION" ]]; then
    CE_RESULT="done"
    CE_FROM_API_VERSION="${CE_FINISHED[0]}" CE_FROM_UI_VERSION="${CE_FINISHED[1]}" CE_BACKUP_PATH="${CE_FINISHED[2]}"
    progress::done
    log::ok "Upgrade complete"
    exit 0
  fi
}

# Sets CE_NEW_JWT=1 when the key has to be replaced; that waits until the upgrade
# really starts.
upgrade::check_secrets() {
  local jwt enc
  CE_NEW_JWT=0
  [[ -n "$CE_API_VERSION" ]] || return 0
  # The API refuses to start without a strong JWT_SECRET_KEY; check before
  # stopping it so a server with legacy keys is not left half-upgraded.
  [[ -f "$SECRETS_FILE" ]] || die "$SECRETS_FILE not found — see the ENCRYPTION_KEY rotation steps before upgrading"
  jwt=$(secrets::get JWT_SECRET_KEY) \
    || die "Make sure it is a regular file owned by clustereye: chown -h clustereye:clustereye $SECRETS_FILE"
  if [[ ${#jwt} -lt 32 || "$jwt" == "clustereye-default-secret-key-change-this-in-production-2024" ]]; then
    CE_NEW_JWT=1
  fi
  enc=$(secrets::get ENCRYPTION_KEY) || die "Could not check ENCRYPTION_KEY"
  if [[ -z "$enc" || "$enc" == 'clustereye-default-32byte-key!!!' ]]; then
    log::warn "ENCRYPTION_KEY is missing or the public default — stored credentials are not protected."
    log::warn "After the upgrade: stop the API, set a new 32-char ENCRYPTION_KEY in $SECRETS_FILE, then run"
    log::warn "  ENCRYPTION_KEY_OLD='clustereye-default-32byte-key!!!' ENCRYPTION_KEY=<new> clustereye-api rotate-encryption-key --apply"
  fi
}

# Everything that can refuse, the quick checks first.
upgrade::check() {
  local reason api_size=0 ui_size=0
  log::step "Checking this server"
  rollback::check_layout
  upgrade::check_secrets
  nginx::check_running
  nginx::detect_listen
  nginx::detect_names
  export CE_PORT CE_HTTP_PORT
  tls::migrate
  CE_SERVED=$(rollback::served)
  if [[ "$CE_SERVED" == *api=down* ]]; then
    [[ -n "$CE_API_VERSION" ]] \
      || die "The API does not work at the moment, so an upgrade of the UI could not be verified. See: journalctl -u clustereye-api -n 100"
    log::warn "The installed API does not work at the moment. If the upgrade fails, it is put back as it is"
  elif [[ "$CE_SERVED" == *api=starting* ]]; then
    [[ -n "$CE_API_VERSION" ]] \
      || die "The API runs but does not answer yet, so an upgrade of the UI could not be verified. Start again when ClusterEye works. See: journalctl -u clustereye-api -n 100"
    log::warn "The installed API runs but does not answer yet; it may still be starting. If the upgrade fails, it is put back and gets more time"
  fi
  if [[ $CE_PACKAGE_MODE == 1 ]]; then
    api_size=$(gzip -dc "$CE_SCRIPT_DIR/api/clustereye-api.gz" | wc -c) \
      && ui_size=$(gzip -dc "$CE_SCRIPT_DIR/ui/clustereye.tar.gz" | wc -c) || die "Could not read the update package"
    rollback::check_space "$api_size" "$ui_size"
    if [[ $CE_NO_BACKUP == 0 ]]; then
      reason=$(backup::check) || upgrade::die_no_backup "$reason"
    fi
  fi
}

upgrade::die_no_backup() {
  die "The database cannot be backed up: $1. If you have a backup of your own, run this with --no-backup"
}

upgrade::backup() {
  local rc=0
  log::step "Backing up the database"
  progress::set backup "Backing up the database"
  backup::run || rc=$?
  # Above 128: a signal, which backup::run caught. Never go on then.
  (( rc <= 128 )) || die "interrupted during the database backup"
  [[ $rc == 0 ]] || upgrade::die_no_backup "see the messages above"
}

# Puts the new files beside the installed ones.
upgrade::stage() {
  progress::set install "Preparing the new version"
  if [[ $CE_PACKAGE_MODE == 1 ]]; then
    package::stage_api "$CE_SCRIPT_DIR"
    package::stage_ui "$CE_SCRIPT_DIR"
  else
    [[ -z "$CE_UI_VERSION" ]] || download::_stage_ui
    [[ -z "$CE_API_VERSION" ]] || download::_stage_api
  fi
  # What could never be verified is refused now.
  if [[ -n "$CE_API_VERSION" ]] && ! download::is_api_version "${BINARY_DEST}.new" "$CE_API_VERSION"; then
    die "The new API does not say that it is version ${CE_API_VERSION}"
  fi
  if [[ -n "$CE_UI_VERSION" ]] && ! download::is_ui_version "${FRONTEND_DEST}.new" "$CE_UI_VERSION"; then
    die "The new UI does not say that it is version ${CE_UI_VERSION}"
  fi
  rollback::_sync "${BINARY_DEST}.new" "${FRONTEND_DEST}.new" || die "Could not store the new version"
  # An API or UI left alone keeps its recorded version. Written now, because a
  # full disk must not undo an upgrade that works.
  download::prepare_installed_versions "${CE_API_VERSION:-$CE_FROM_API_VERSION}" "${CE_UI_VERSION:-$CE_FROM_UI_VERSION}" \
    || die "Could not write in $CE_UPGRADE_DIR"
  progress::prepare_done
  nginx::prepare
  rollback::check_space 0 0
}

# ── The switch ──────────────────────────────────────────────

# From rollback::begin on, whatever ends this restores the previous version.
upgrade::switch() {
  local components="${CE_API_VERSION:+api}" domain ui
  components+="${CE_UI_VERSION:+ ui}"
  # Read before the UI, config.js included, is replaced. Older config.js files
  # carry the domain in API_URL, newer ones in a comment.
  domain=$(grep -oP "(API_URL:\s*'|Installed for )https?://\K[^':/\s]*" "$FRONTEND_DEST/config.js" 2>/dev/null | head -1 || true)
  ui="${CE_UI_VERSION:-${CE_FROM_UI_VERSION:-unknown}}"

  # On disk before in-progress: the server recovers with it at boot.
  if [[ $CE_PACKAGE_MODE == 1 ]]; then package::store "$CE_SCRIPT_DIR"; fi
  rollback::begin "$components"
  progress::set install "Installing the new version"
  if [[ -n "$CE_API_VERSION" ]]; then
    if [[ $CE_NEW_JWT == 1 ]]; then
      log::warn "JWT_SECRET_KEY missing or weak — generating a new one (users will need to log in again)"
      secrets::set JWT_SECRET_KEY "$(rand_hex 32)" || die "Could not replace the weak JWT_SECRET_KEY"
    fi
    log::info "The API is stopped now. Monitoring data collection pauses until the new version runs; agents reconnect by themselves."
    systemctl stop clustereye-api || die "Could not stop clustereye-api"
    download::_install_staged_api
  fi
  if [[ -n "$CE_UI_VERSION" ]]; then download::_install_staged_ui; fi

  # config.js: same-origin API_URL, so the UI works under any host name and the
  # API needs no cross-origin CORS. nginx: security headers on every response
  # and no CORS headers of its own (pentest 2026-09). Both are safe to re-render
  # on any install: ports come from the existing nginx config.
  (export CE_DOMAIN="${domain:-localhost}" CE_UI_VERSION="$ui"; config::_render_config_js)
  # On disk before nginx gets the new configuration: upgrade::finishable.
  sync -- "$FRONTEND_DEST/config.js" "$FRONTEND_DEST" "${FRONTEND_DEST%/*}" "${BINARY_DEST%/*}"
  nginx::refresh
  verify::nginx_loaded "$CE_NGINX_ID" \
    || die "nginx did not load the new configuration. See its error log, often /var/log/nginx/error.log"
  if [[ -n "$CE_API_VERSION" ]]; then verify::start_api || die "The new API could not be started"; fi
}

upgrade::verify() {
  log::step "Checking the new version"
  if ! verify::upgrade "$CE_API_VERSION" "$CE_UI_VERSION"; then
    verify::show_log
    die "$VERIFY_REASON"
  fi
  log::ok "The new version works"
}

# The new version counts as installed once in-progress is gone.
upgrade::commit() {
  local rc=0
  # Only a moment is left, and a signal must not undo what works.
  trap '' HUP INT TERM
  download::commit_installed_versions || die "Could not record the installed versions"
  rollback::_sync "$BINARY_DEST" "$FRONTEND_DEST" "$NGINX_CONF" "$NGINX_INC_DIR" "$(download::_versions_file)" \
    && sync -- "${BINARY_DEST%/*}" "${FRONTEND_DEST%/*}" "${NGINX_CONF%/*}" || die "Could not store the new version"
  rollback::finish || rc=$?
  [[ $rc != 1 ]] || die "Could not remove $ROLLBACK_FLAG"
  CE_RESULT="done"
  progress::done
  # Not after an upgrade of the UI alone: the next of the API is still to come.
  if [[ $rc == 0 && -n "$CE_API_VERSION" ]]; then rollback::end_series || true; fi

  # A restore needed these until now.
  if [[ $rc == 0 ]]; then
    nginx::remove_legacy_includes || true
    tls::remove_legacy || log::warn "Could not clean up $TLS_OLD_DIR"
    # Not before: with the previous API back, a new helper would be wrong.
    helper::install || true
  fi
}

# ── An upgrade that was cut off ─────────────────────────────

# Call it with the lock held, signals ignored, and in-progress there. Finishes
# that upgrade when its new version is complete and works, else puts the
# previous one back. Ends the script with 4 when that fails.
upgrade::recover() {
  # Those of that upgrade.
  local CE_API_VERSION CE_UI_VERSION CE_FROM_API_VERSION CE_FROM_UI_VERSION CE_BACKUP_PATH
  # Its id too, never that of this run, whose own upgrade has not begun.
  local CE_RUN_ID; CE_RUN_ID=$(rollback::_value "$ROLLBACK_FLAG" run_id)
  CE_API_VERSION=$(rollback::_value "$ROLLBACK_FLAG" api)
  CE_UI_VERSION=$(rollback::_value "$ROLLBACK_FLAG" ui)
  CE_FROM_API_VERSION=$(rollback::_value "$ROLLBACK_FLAG" from_api)
  CE_FROM_UI_VERSION=$(rollback::_value "$ROLLBACK_FLAG" from_ui)
  CE_BACKUP_PATH=$(rollback::_value "$ROLLBACK_FLAG" backup)

  log::warn "An earlier upgrade did not finish"
  rollback::drop_package_files   # room for what follows
  if upgrade::finishable; then
    local certs keys pass CE_NGINX_TLS_CERT CE_NGINX_TLS_KEY CE_NGINX_TLS_MORE
    tls::_configured   # for the note that tls::remove_legacy leaves
    tls::_use
    # Usually still there. Without it, the marker itself was already replaced.
    [[ -s "$(download::_versions_file).new" ]] \
      || download::prepare_installed_versions "${CE_API_VERSION:-$CE_FROM_API_VERSION}" "${CE_UI_VERSION:-$CE_FROM_UI_VERSION}" \
      || die "Could not write in $CE_UPGRADE_DIR"
    upgrade::commit
    CE_RESULT="" CE_FINISHED=("$CE_FROM_API_VERSION" "$CE_FROM_UI_VERSION" "$CE_BACKUP_PATH")
    CE_UNCHANGED="The interrupted upgrade was completed, nothing else was changed"
    log::ok "Its new version works, so the interrupted upgrade is now complete:${CE_API_VERSION:+ api $CE_API_VERSION}${CE_UI_VERSION:+ ui $CE_UI_VERSION}"
  elif (trap - ERR; rollback::restore); then
    CE_UNCHANGED="The interrupted upgrade was undone, nothing else was changed"
  else
    CE_RESULT=recover_failed
    exit 4
  fi
}

# For an upgrade that was complete, but cut off before it had removed the old
# files: does that. Under the condition of upgrade::finishable: nginx answers with
# the id of the installed configuration, which an earlier version does not have.
# in-progress is gone, also from the disk, so no restore can need the files.
upgrade::clean_up() {
  local id rc certs keys pass CE_NGINX_TLS_CERT CE_NGINX_TLS_KEY CE_NGINX_TLS_MORE
  id=$(nginx::_installed_id)
  [[ -n "$id" ]] && verify::_nginx_has "$id" && sync -- "$CE_UPGRADE_DIR" || return 0
  nginx::remove_legacy_includes || true
  [[ -e "$TLS_OLD_DIR" || -L "$TLS_OLD_DIR" ]] || return 0
  rc=0; tls::_old_in_use || rc=$?
  [[ $rc == 1 ]] || return 0
  # The marker tells that the upgrade copied the certificate from that folder.
  if [[ ! -e "$TLS_MARKER" ]]; then
    log::info "$TLS_OLD_DIR is still there, and nginx does not use it. If you do not need it, delete it; it can contain private keys"
    return 0
  fi
  tls::_configured
  tls::_use
  tls::remove_legacy || log::warn "Could not clean up $TLS_OLD_DIR"
}

# The end of a run with --recover. <interrupted>: 1 when there was something.
upgrade::end_recovery() { # <interrupted>
  local api ui
  if [[ $1 == 0 ]]; then
    progress::settle
    upgrade::clean_up
    helper::install || true   # in case it was not possible before
    api=$(download::installed_version api) ui=$(download::installed_version ui)
    log::ok "Nothing to recover: no upgrade was cut off halfway. Installed: api ${api:-unknown}, ui ${ui:-unknown}"
    if ! systemctl is-active --quiet clustereye-api; then
      log::warn "But the API does not run. No interrupted upgrade is the reason; see:"
      log::warn "  systemctl status clustereye-api"
      log::warn "  journalctl -u clustereye-api -n 100"
    fi
    CE_RESULT=nothing
    exit 0
  elif [[ ${#CE_FINISHED[@]} == 0 ]]; then
    CE_RESULT=recovered
    exit 3
  fi
  CE_RESULT="done"
  exit 0
}

# True when the new version of that upgrade is installed completely, runs and
# answers. nginx gets the configuration with the new id after everything else
# is in place, so without it something can be missing, config.js for example.
# Called from "if", where set -e is off.
upgrade::finishable() {
  local id
  id=$(rollback::_value "$ROLLBACK_FLAG" nginx_id)
  [[ -n "$id" && -n "$CE_API_VERSION$CE_UI_VERSION" ]] || return 1
  if [[ -n "$CE_API_VERSION" ]]; then download::is_api_version "$BINARY_DEST" "$CE_API_VERSION" || return 1; fi
  if [[ -n "$CE_UI_VERSION" ]]; then download::is_ui_version "$FRONTEND_DEST" "$CE_UI_VERSION" || return 1; fi
  systemctl is-active --quiet clustereye-api || return 1
  verify::nginx_loaded "$id" || return 1
  log::info "Its new version is installed and runs. Checking it"
  verify::upgrade "$CE_API_VERSION" "$CE_UI_VERSION" || { log::warn "It does not work: $VERIFY_REASON"; return 1; }
}

# In a function, so that bash has read all of it before anything runs.
main() {
  upgrade::parse_args "$@"
  # A closed terminal must not end the script, least of all during a restore.
  trap '' PIPE
  trap upgrade::on_exit EXIT
  upgrade::bootstrap

  # Source libraries
  source "${CE_SCRIPT_DIR}/lib/common.sh"
  source "${CE_SCRIPT_DIR}/lib/secrets.sh"
  source "${CE_SCRIPT_DIR}/lib/download.sh"
  source "${CE_SCRIPT_DIR}/lib/verify.sh"
  source "${CE_SCRIPT_DIR}/lib/config.sh"
  source "${CE_SCRIPT_DIR}/lib/tls.sh"
  source "${CE_SCRIPT_DIR}/lib/nginx.sh"
  source "${CE_SCRIPT_DIR}/lib/progress.sh"
  source "${CE_SCRIPT_DIR}/lib/rollback.sh"
  source "${CE_SCRIPT_DIR}/lib/backup.sh"
  source "${CE_SCRIPT_DIR}/lib/helper.sh"
  local lib=package   # curl mode does not download this one
  if [[ $CE_PACKAGE_MODE == 1 ]]; then source "${CE_SCRIPT_DIR}/lib/${lib}.sh"; fi

  require_root
  # Bare run: show latest vs installed and require --yes.
  if [[ $CE_PACKAGE_MODE == 0 && $CE_RECOVER == 0 && $CE_ASSUME_YES == 0 && -z "$CE_API_VERSION$CE_UI_VERSION" ]]; then
    local rc=0
    download::plan_upgrade || rc=$?
    if rollback::interrupted; then
      log::warn "An earlier upgrade did not finish. The next upgrade first finishes it or puts its previous version back; --recover does only that"
    fi
    [[ $rc == 0 ]] || exit $rc
  fi
  [[ -f /etc/systemd/system/clustereye-api.service ]] \
    || die "ClusterEye does not appear to be installed. Run install.sh first."

  upgrade::trap_signals
  rollback::lock
  CE_LOCKED=1
  if rollback::interrupted; then
    trap '' HUP INT TERM
    upgrade::recover
    [[ $CE_RECOVER == 0 ]] || upgrade::end_recovery 1
    upgrade::trap_signals
  fi
  [[ $CE_RECOVER == 0 ]] || upgrade::end_recovery 0
  progress::begin
  # The scripts of an earlier package must not recover this upgrade at boot.
  if [[ $CE_PACKAGE_MODE == 0 ]]; then rm -rf -- "${CE_UPGRADE_DIR}/package"; fi

  CE_FROM_API_VERSION=$(download::installed_version api)
  CE_FROM_UI_VERSION=$(download::installed_version ui)
  if [[ $CE_PACKAGE_MODE == 1 ]]; then
    upgrade::open_package
  else
    # Explicit versions or "latest".
    download::plan_upgrade || { DIE_REASON="the latest version could not be determined"; exit 1; }
    upgrade::stop_if_finished
  fi
  log::step "Upgrading ClusterEye"

  upgrade::check
  if [[ $CE_PACKAGE_MODE == 1 && $CE_NO_BACKUP == 0 ]]; then upgrade::backup; fi
  upgrade::stage
  rollback::snapshot "$CE_SERVED"
  upgrade::switch
  upgrade::verify
  upgrade::commit

  log::ok "Upgrade complete"
  if [[ -n "$CE_API_VERSION" ]]; then log::info "  API: v${CE_API_VERSION}"; fi
  if [[ -n "$CE_UI_VERSION" ]]; then log::info "  UI:  v${CE_UI_VERSION}"; fi
  if [[ -n "${CE_BACKUP_PATH:-}" ]]; then log::info "  Database backup: ${CE_BACKUP_PATH}"; fi
}

main "$@"
