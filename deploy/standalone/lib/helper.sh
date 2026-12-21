#!/usr/bin/env bash
# helper.sh — Install what starts an upgrade that was requested in the UI, and
# what recovers at boot. Needs common.sh and download.sh.
#
# The API, as user clustereye, writes a request to HELPER_INBOX. The path unit then
# starts the root-owned API binary with the subcommand "upgrade-helper", which
# checks the package and runs its upgrade.sh.

readonly HELPER_MARK="clustereye-upgrade-helper/1"   # in every API that has the subcommand
readonly HELPER_INBOX="/var/lib/clustereye/upgrade"
readonly HELPER_VERSION_FILE="${CE_UPGRADE_DIR}/helper-version"   # there: the helper is installed
readonly HELPER_EXCLUDE_FILE="${CE_UPGRADE_DIR}/backup-exclude.txt"   # for the API's estimate
readonly HELPER_UNIT_DIR="/etc/systemd/system"
readonly HELPER_UNITS=(clustereye-upgrade.path clustereye-upgrade.service clustereye-upgrade-recover.service)

# Installs the helper, or removes it when the installed API does not have it. A
# failure is only a warning. It can run inside the service that it installs, so it
# never stops or restarts that one.
helper::install() {
  if ! LC_ALL=C grep -qaF -- "$HELPER_MARK" "$BINARY_DEST"; then
    helper::remove
  elif helper::_install; then
    log::ok "Upgrade helper installed"
  else
    rm -f -- "$HELPER_VERSION_FILE"
    log::warn "The upgrade helper could not be installed, so upgrades cannot be started in the ClusterEye UI. Everything else works. Correct the cause, then run upgrade.sh with --recover, which tries it again"
  fi
}

# Called from "elif", where set -e is off.
helper::_install() {
  local unit pg
  # The local PostgreSQL's service, as install.sh wrote it for the API; none for
  # a database on another server.
  pg=$(sed -n 's/^After=.*\( postgresql[A-Za-z0-9@._-]*\.service\).*/\1/p' "$HELPER_UNIT_DIR/clustereye-api.service" | head -n 1) || return 1
  helper::_make_inbox || return 1
  helper::_put "${CE_SCRIPT_DIR}/lib/backup-exclude.txt" "$HELPER_EXCLUDE_FILE" || return 1
  for unit in "${HELPER_UNITS[@]}"; do
    helper::_put "${CE_SCRIPT_DIR}/templates/$unit" "$HELPER_UNIT_DIR/$unit" || return 1
  done
  systemctl daemon-reload || return 1
  # One that reached a start limit needs both: this, and the start below.
  systemctl reset-failed "${HELPER_UNITS[@]}" 2>/dev/null || true
  systemctl enable --quiet clustereye-upgrade.path clustereye-upgrade-recover.service || return 1
  systemctl start clustereye-upgrade.path || return 1
  if [[ -d "$HELPER_UNIT_DIR/multi-user.target.wants" ]]; then sync -- "$HELPER_UNIT_DIR/multi-user.target.wants" || return 1; fi
  sync -- "$HELPER_UNIT_DIR" || return 1
  helper::_put <(echo 1) "$HELPER_VERSION_FILE"
}

# Replaces <dest>, on disk. Uses pg of _install.
helper::_put() { # <source> <dest>
  sed "s/ postgresql\.service/${pg}/" "$1" > "$2.tmp" && chown root:root "$2.tmp" && chmod 0644 "$2.tmp" \
    && sync -- "$2.tmp" && mv -fT -- "$2.tmp" "$2" && sync -- "${2%/*}" \
    || { rm -f -- "$2.tmp"; return 1; }
}

# /var/lib/clustereye belongs to clustereye, who can have put anything there, a link
# for example. So that user makes the folder, and moves aside what is in its place.
helper::_make_inbox() {
  (cd / && run_as --timeout 10 clustereye sh -c '
    if [ -L "$1" ] || { [ -e "$1" ] && ! { [ -d "$1" ] && [ -O "$1" ]; }; }; then
      mv -T -- "$1" "$1.old-$(date +%Y%m%d%H%M%S)" || exit 1
    fi
    [ -d "$1" ] || mkdir -- "$1" || exit 1
    chmod 0700 -- "$1"' sh "$HELPER_INBOX")
}

# Does nothing when the helper is not installed.
helper::remove() {
  local unit found=0
  for unit in "${HELPER_UNITS[@]}"; do
    if [[ -e "$HELPER_UNIT_DIR/$unit" || -L "$HELPER_UNIT_DIR/$unit" ]]; then found=1; fi
  done
  rm -f -- "$HELPER_VERSION_FILE" "$HELPER_EXCLUDE_FILE" || true
  [[ $found == 1 ]] || return 0
  # Not waited for: at a shutdown systemd stops it only after the service we may be in.
  systemctl stop --no-block clustereye-upgrade.path || true
  for unit in "${HELPER_UNITS[@]}"; do
    rm -f -- "$HELPER_UNIT_DIR/$unit" "$HELPER_UNIT_DIR/multi-user.target.wants/$unit" || log::warn "Could not remove $HELPER_UNIT_DIR/$unit"
  done
  # Inside one of these services a reload would take away its time limits, and
  # systemd could end it. It then reads the change another time.
  [[ -n "${CE_UNATTENDED:-}${INVOCATION_ID:-}" ]] || systemctl daemon-reload || true
  log::info "This API has no upgrade helper, so the units of the helper were removed"
}
