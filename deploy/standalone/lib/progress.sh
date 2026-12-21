#!/usr/bin/env bash
# progress.sh — Publish the upgrade's progress in ${CE_UPGRADE_DIR}/status.json,
# which the API reads, and, for a run from the UI, a part of it in
# ${PROGRESS_PUBLIC_DIR}/<run id>.json, which nginx serves. Needs common.sh.

CE_PROGRESS_STARTED_AT=""
readonly PROGRESS_PUBLIC_DIR="/usr/share/clustereye/upgrade-status"   # here SELinux lets nginx read
readonly PROGRESS_DONE="The upgrade is complete"

# status.json is one JSON object. Its fields: format (1; raised when a field changes
# its meaning), phase, exit_code, message, api_version, ui_version,
# from_api_version, from_ui_version, started_at, updated_at, backup_path, run_id
# (CE_RUN_ID, which the upgrade helper sets; empty for other runs).
# exit_code is null while a run is under way. Then it is that of upgrade.sh, which
# tells the two kinds of "failed" apart: 1, nothing was changed, and 4, the
# previous version could not be put back. null with "failed": the run was cut off,
# and how far it came is not known. A run that is refused because another one has
# the lock, or before it takes the lock, writes nothing.

# progress::set <phase> [message] [exit code, for "failed"]. Versions and the backup path come from
# CE_API_VERSION, CE_UI_VERSION, CE_FROM_API_VERSION, CE_FROM_UI_VERSION and
# CE_BACKUP_PATH. Reporting must never stop an upgrade or a restore, so a file
# that cannot be written is only a warning.
progress::set() {
  local phase="$1" message="${2:-}" CE_PROGRESS_EXIT="${3:-}" now
  case "$phase" in
    verify|backup|install|schema|check|rolling_back|done|rolled_back|failed) ;;
    *) log::err "progress::set: unknown phase '$phase'"; return 1 ;;
  esac
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  CE_PROGRESS_STARTED_AT="${CE_PROGRESS_STARTED_AT:-$now}"
  progress::_write "$phase" "$message" "$now" || log::warn "Could not write ${CE_UPGRADE_DIR}/status.json"
}

# For the beginning of a run. Removes the status of an earlier one: on a full disk
# its end would stand for the end of this one. Public files go after a day.
progress::begin() {
  local f made now
  rm -f -- "${CE_UPGRADE_DIR}/status.json" "${CE_UPGRADE_DIR}/status.json.done" && sync -- "$CE_UPGRADE_DIR" \
    || die "Could not write in $CE_UPGRADE_DIR"
  now=$(date +%s)
  for f in "$PROGRESS_PUBLIC_DIR"/*.json*; do
    if [[ -f "$f" ]] && made=$(stat -c %Y -- "$f") && (( now - made > 86400 )); then rm -f -- "$f" || true; fi
  done
}

# For the end of an upgrade: progress::prepare_done while there is disk space;
# then progress::done publishes at least that, also on a full disk.
progress::prepare_done() {
  progress::_write "done" "$PROGRESS_DONE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${CE_UPGRADE_DIR}/status.json.done" \
    || die "Could not write in $CE_UPGRADE_DIR"
}
progress::done() {
  local file="${CE_UPGRADE_DIR}/status.json"
  if progress::_write "done" "$PROGRESS_DONE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; then
    rm -f "${file}.done"
  else
    { mv -fT "${file}.done" "$file" && sync -- "$CE_UPGRADE_DIR"; } 2>/dev/null || log::warn "Could not write $file"
  fi
}

# Corrects the status of a run that was cut off, when nothing is left of it to
# recover, so that it says no more than what is known: whether the versions of
# that run are the installed ones, and else that it did not get further than the
# backup. After a power failure the file can be empty; progress::prepare_done has
# then left the versions, if the run came that far. Otherwise nothing is known of
# it, and the file goes. Needs download.sh and the upgrade lock.
progress::settle() {
  local file="${CE_UPGRADE_DIR}/status.json" from phase api ui CE_API_VERSION CE_UI_VERSION CE_FROM_API_VERSION CE_FROM_UI_VERSION CE_BACKUP_PATH CE_RUN_ID
  from="$file" phase=$(progress::_read phase "$file")
  case "$phase" in
    done|rolled_back|failed) return 0 ;;
    "")
      from="${file}.done"
      if [[ -z "$(progress::_read phase "$from")" ]]; then
        [[ -f "$file" ]] || return 0
        rm -f -- "$file" || return 0
        log::warn "$file was damaged and has been removed. It is not known how the last upgrade ended"
        return 0
      fi ;;
  esac
  CE_API_VERSION=$(progress::_read api_version "$from") CE_UI_VERSION=$(progress::_read ui_version "$from")
  CE_FROM_API_VERSION=$(progress::_read from_api_version "$from") CE_FROM_UI_VERSION=$(progress::_read from_ui_version "$from")
  CE_RUN_ID=$(progress::_read run_id "$from") CE_BACKUP_PATH=$(progress::_read backup_path "$from") CE_PROGRESS_STARTED_AT=$(progress::_read started_at "$from")
  api=$(download::installed_version api) ui=$(download::installed_version ui)
  if [[ -n "$CE_API_VERSION$CE_UI_VERSION" && "${CE_API_VERSION:-$api}" == "$api" && "${CE_UI_VERSION:-$ui}" == "$ui" ]]; then
    progress::set "done" "$PROGRESS_DONE"
  elif [[ "$phase" == verify || "$phase" == backup ]]; then
    progress::set failed "The upgrade was cut off before anything was changed" 1
  else
    progress::set failed "The upgrade was cut off and its versions are not installed. Installed: api ${api:-unknown}, ui ${ui:-unknown}"
  fi
  rm -f -- "${file}.done"
}

# A value of status.json or of its prepared copy, as _write wrote it.
progress::_read() { # <name> <file>
  sed -n "s/^.*[{,]\"$1\":\"\([^\"]*\)\".*/\1/p" "$2" 2>/dev/null | head -n 1 || true
}

# How a run ended is on disk when this returns, so that a power failure cannot
# take it away. The steps before are not flushed: that can take long while a
# backup is written.
progress::_write() { # <phase> <message> <time> [file]
  local file="${4:-${CE_UPGRADE_DIR}/status.json}" flush=: code=null phase rc=0
  case "$1" in done|rolled_back|failed) flush=sync ;; esac
  case "$1" in done) code=0 ;; rolled_back) code=3 ;; failed) code="${CE_PROGRESS_EXIT:-null}" ;; esac
  phase=$(progress::_json "$1")
  install -d -m 0755 "$CE_UPGRADE_DIR" 2>/dev/null || return 1
  progress::_put "$file" "$flush" "$(
    printf '{"format":1,"phase":%s,"exit_code":%s,"message":%s,' "$phase" "$code" "$(progress::_json "$2")"
    printf '"api_version":%s,"ui_version":%s,' \
      "$(progress::_json "${CE_API_VERSION:-}")" "$(progress::_json "${CE_UI_VERSION:-}")"
    printf '"from_api_version":%s,"from_ui_version":%s,' \
      "$(progress::_json "${CE_FROM_API_VERSION:-}")" "$(progress::_json "${CE_FROM_UI_VERSION:-}")"
    printf '"started_at":%s,"updated_at":%s,"backup_path":%s,"run_id":%s}' "$(progress::_json "$CE_PROGRESS_STARTED_AT")" \
      "$(progress::_json "$3")" "$(progress::_json "${CE_BACKUP_PATH:-}")" "$(progress::_json "${CE_RUN_ID:-}")"
  )" || rc=1
  # Everybody who knows the id can read this one: no message, version or path. Without
  # it the UI only waits for the API, so a failure is not worth a message.
  if [[ -z "${4:-}" && "${CE_RUN_ID:-}" =~ ^[0-9a-f]{32}$ ]]; then
    { install -d -m 0755 -o root -g root "$PROGRESS_PUBLIC_DIR" \
        && progress::_put "$PROGRESS_PUBLIC_DIR/${CE_RUN_ID}.json" "$flush" \
             "$(printf '{"format":1,"phase":%s,"exit_code":%s,"updated_at":%s}' "$phase" "$code" "$(progress::_json "$3")")"; } 2>/dev/null || true
  fi
  return "$rc"
}

# Replaces <file>. On a full disk, where there is no room for a new file, it writes
# over the old one, padded to its length: that needs no more space.
progress::_put() { # <file> <"sync", or ":" for no flush> <text>
  local text
  if { printf '%s\n' "$3" > "$1.tmp" && chmod 0644 "$1.tmp" && { "$2" -- "$1.tmp" || true; } && mv -fT "$1.tmp" "$1"; } 2>/dev/null; then
    "$2" -- "${1%/*}" 2>/dev/null || true
    return 0
  fi
  rm -f "$1.tmp" 2>/dev/null
  { [[ -f "$1" ]] && printf -v text '%-*s' "$(stat -c %s -- "$1")" "$3" && printf '%s\n' "$text" 1<> "$1"; } 2>/dev/null || return 1
  "$2" -- "$1" 2>/dev/null || true
}

# A JSON string. Control characters become spaces; in text that is not valid
# UTF-8 every byte outside printable ASCII becomes "?".
progress::_json() {
  local s="${1//[[:cntrl:]]/ }"
  if ! is_utf8 "$s"; then
    s=$(printf '%s' "$s" | LC_ALL=C tr -c ' -~' '?')
  fi
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}
