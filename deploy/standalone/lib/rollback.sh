#!/usr/bin/env bash
# rollback.sh — Keep the previous version during an upgrade and put it back.
# Needs common.sh, secrets.sh, download.sh, tls.sh, nginx.sh, progress.sh, verify.sh
# and backup.sh; rollback::lock only common.sh.
#
# Everything is in ${CE_UPGRADE_DIR}, which only root can change:
#   lock          held while an upgrade or a restore runs
#   previous/     the version before the upgrade: API binary, web/ with
#                 config.js, nginx files, versions marker, and what it served
#   in-progress   exists from before the first change until the new version is
#                 verified, or the previous one is back
#   first-backup  which database backup to keep, see "The first backup of a series"
# While in-progress exists, previous/ is complete and on disk, and is never
# replaced. Whoever finds in-progress without a running upgrade has to finish that
# upgrade or restore: upgrade::recover.

readonly ROLLBACK_DIR="${CE_UPGRADE_DIR}/previous"
readonly ROLLBACK_FLAG="${CE_UPGRADE_DIR}/in-progress"
readonly ROLLBACK_FIRST="${CE_UPGRADE_DIR}/first-backup"
readonly ROLLBACK_BACKUPS="${CE_UPGRADE_DIR}/backups"
readonly ROLLBACK_SERIES=86400   # seconds, see "The first backup of a series"
readonly ROLLBACK_RESERVE=$((100 * 1024 * 1024))   # disk space that stays free

# Takes the lock, or dies. The kernel releases it when the script ends, however.
rollback::lock() {
  install -d -m 0755 -o root -g root "$CE_UPGRADE_DIR" || die "Could not create $CE_UPGRADE_DIR"
  exec {ROLLBACK_LOCK_FD}>> "${CE_UPGRADE_DIR}/lock" || die "Could not write in $CE_UPGRADE_DIR"
  flock -n "$ROLLBACK_LOCK_FD" || die "Another upgrade is running"
}

# ── Checks before anything is changed ───────────────────────

# Dies when the installed version cannot be kept, or not be replaced by renaming.
rollback::check_layout() {
  local path
  [[ -s "$BINARY_DEST" ]] || die "The installed API was not found: $BINARY_DEST. Run install.sh to repair this server"
  [[ -f "$FRONTEND_DEST/index.html" ]] || die "The installed UI was not found in $FRONTEND_DEST. Run install.sh to repair this server"
  for path in "$BINARY_DEST" "$FRONTEND_DEST" "$NGINX_CONF" "$NGINX_LOCATIONS_INC" "$NGINX_SECURITY_HEADERS_INC"; do
    ! rollback::_mounted "$path" \
      || die "$path is, or contains, a mount point, so it cannot be replaced safely. Copy its files to the disk of ${path%/*}, unmount it and start again"
  done
}

# True when <path> or something below it is a mount point. It could not be
# renamed, and deleting the old version would empty what is mounted there.
rollback::_mounted() {
  local path table=/proc/self/mountinfo
  if [[ "${CE_TESTING:-}" == 1 ]]; then table="${CE_MOUNTINFO:-$table}"; fi
  path="$(realpath -m -- "${1%/*}")/${1##*/}"
  awk -v p="$path" '$5 == p || index($5, p "/") == 1 { found = 1 } END { exit !found }' "$table"
}

# rollback::check_space <bytes of the new API> <bytes of the new UI>: dies unless
# there is room for them, the snapshot and the copies a restore makes. Zero for
# what is staged already.
rollback::check_space() {
  local api ui dir bytes avail mount
  local -A need=() free=()
  api=$(stat -Lc %s -- "$BINARY_DEST") && ui=$(du -s --block-size=1 -- "$FRONTEND_DEST/.") \
    || die "Could not determine the size of the installed version"
  ui="${ui%%[!0-9]*}"
  while read -r dir bytes; do
    read -r avail mount < <(df -B1 --output=avail,target -- "$dir" 2>/dev/null | tail -n 1) \
      && [[ "$avail" =~ ^[0-9]+$ ]] || die "Could not determine the free space of $dir"
    if [[ "${CE_TESTING:-}" == 1 ]]; then avail="${CE_FREE_BYTES:-$avail}"; fi
    need[$mount]=$(( ${need[$mount]:-$ROLLBACK_RESERVE} + bytes ))
    free[$mount]=$avail
  done <<< "$CE_UPGRADE_DIR $((api + ui))
${BINARY_DEST%/*} $((api + $1))
${FRONTEND_DEST%/*} $((ui + $2))"
  for mount in "${!need[@]}"; do
    (( free[$mount] >= need[$mount] )) \
      || die "Not enough free space on $mount: the upgrade needs $(numfmt --to=iec-i --suffix=B --round=up "${need[$mount]}"), $(numfmt --to=iec-i --suffix=B --round=down "${free[$mount]}") free"
  done
}

# ── Snapshot ────────────────────────────────────────────────

# Files besides the binary and the UI that an upgrade changes.
rollback::_files() {
  printf '%s\n' "$NGINX_CONF" "$NGINX_LOCATIONS_INC" "$NGINX_SECURITY_HEADERS_INC" "$(download::_versions_file)"
}

# Replaces previous/ with the installed version. Dies, with nothing but
# previous/ changed, when that fails. <served> is what rollback::served printed.
rollback::snapshot() { # <served>
  local new="${ROLLBACK_DIR}.new" file
  [[ ! -e "$ROLLBACK_FLAG" ]] || die "The previous version is still needed"
  log::info "Keeping the installed version in $ROLLBACK_DIR"
  rm -rf "$new" "${ROLLBACK_DIR}.old"
  (umask 077; mkdir "$new" "$new/web" "$new/files") || die "Could not create $new"
  # -a also keeps SELinux labels, without which systemd may not run the binary.
  cp -aL -- "$BINARY_DEST" "$new/clustereye-api" && cp -a -- "$FRONTEND_DEST/." "$new/web/" \
    || die "Could not keep a copy of the installed version"
  while IFS= read -r file; do
    [[ -e "$file" || -L "$file" ]] || continue
    cp -a -- "$file" "$new/files/" || die "Could not keep a copy of $file"
  done < <(rollback::_files)
  printf '%s\n' "$1" > "$new/served" || die "Could not write in $new"
  rollback::_sync "$new" || die "Could not store $new"

  if [[ -e "$ROLLBACK_DIR" ]]; then mv -T "$ROLLBACK_DIR" "${ROLLBACK_DIR}.old" || die "Could not replace $ROLLBACK_DIR"; fi
  mv -T "$new" "$ROLLBACK_DIR" && sync -- "$CE_UPGRADE_DIR" || die "Could not create $ROLLBACK_DIR"
  rm -rf "${ROLLBACK_DIR}.old"
}

# Prints what the installed version serves now, so that a restore can be judged
# by it: "api=<version>" and "ui=<version>", "down" for what does not answer,
# nothing for an answer without a version. An API that is just starting, or that
# systemd starts again, gets a minute. After that "api=starting" means that it
# has run for half of it without a pause and that nothing listens on its port: it
# may only need longer.
rollback::served() {
  local api=down ui=down i=0 dead=0 end probe since n="" m
  probe=$(verify::_limit CE_VERIFY_PROBE 60)
  since=$(verify::_now) end=$((since + probe))
  while :; do
    i=$((i + 1))
    m=$(verify::_restarts)
    if [[ "$m" != "${n:=$m}" ]] || ! verify::_running; then n=$m since=$(verify::_now); fi
    if [[ $api == down ]] && verify::_api ""; then api="$VERIFY_API_SEEN"; fi
    if [[ $ui == down ]] && verify::_ui ""; then ui="$VERIFY_UI_SEEN"; fi
    [[ $api == down || $ui == down ]] || break
    case "$(systemctl is-active clustereye-api 2>/dev/null || true)" in failed|inactive) dead=$((dead + 1)) ;; *) dead=0 ;; esac
    # nginx was found running before, so it gets only three tries.
    if (( i >= 3 )) && [[ $api != down || $dead -ge 3 ]]; then break; fi
    (( $(verify::_now) < end )) || break
    sleep 1
  done
  if [[ $api == down ]] && (( $(verify::_now) - since >= probe / 2 )) && ! verify::_port_open; then api=starting; fi
  printf 'api=%s\nui=%s\n' "$api" "$ui"
}

# fsyncs files, and directories with everything in them.
rollback::_sync() (
  shopt -s globstar dotglob nullglob
  files=()
  for path in "$@"; do
    [[ -e "$path" ]] || continue
    if [[ -d "$path" ]]; then entries=("$path"/**); else entries=("$path"); fi
    for entry in "${entries[@]}"; do
      if [[ -f "$entry" || -d "$entry" ]] && [[ ! -L "${entry%/}" ]]; then files+=("$entry"); fi
    done
  done
  for ((i = 0; i < ${#files[@]}; i += 500)); do
    sync -- "${files[@]:i:500}" || exit 1
  done
)

# ── In progress ─────────────────────────────────────────────

# rollback::begin <components>: from here on every way out is a verified upgrade
# or a restore. Components: "api", "ui" or "api ui".
rollback::begin() {
  local tmp="${ROLLBACK_FLAG}.tmp"
  { printf 'components=%s\n' "$1"
    printf 'api=%s\nui=%s\n' "${CE_API_VERSION:-}" "${CE_UI_VERSION:-}"
    printf 'from_api=%s\nfrom_ui=%s\n' "${CE_FROM_API_VERSION:-}" "${CE_FROM_UI_VERSION:-}"
    printf 'backup=%s\n' "${CE_BACKUP_PATH:-}"
    printf 'nginx_id=%s\nnginx_sum=%s\n' "${CE_NGINX_ID:-}" "${NGINX_SUM:-}"
    printf 'run_id=%s\n' "${CE_RUN_ID:-}"
  } > "$tmp" && sync -- "$tmp" && mv -fT "$tmp" "$ROLLBACK_FLAG" && sync -- "$CE_UPGRADE_DIR" \
    || die "Could not write $ROLLBACK_FLAG"
}

# Prints a value of <file> with "key=value" lines. Only for files of root's.
rollback::_value() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1 || true; }

# Returns 1 when in-progress is still there, 2 when it is gone but could come
# back after a power failure: then keep what a restore needs.
rollback::finish() {
  rm -f "$ROLLBACK_FLAG" || return 1
  sync -- "$CE_UPGRADE_DIR" || return 2
}

# ── Restore ─────────────────────────────────────────────────

# rollback::restore [<reason>]: puts the version in previous/ back and checks it.
# Returns 0 with in-progress removed when it runs again, or when nothing but what
# was down before does not; else 1 with the next steps printed. It can be
# interrupted at any point and run again. Run it in a subshell with signals
# ignored; it goes on after an error, because half a restore is worse.
rollback::restore() {
  local reason="${1:-}" components api ui bad=0 skip="" down="" file start=0 stopped=0 i message want
  # For status.json; the flag also has them after a power failure.
  local CE_API_VERSION CE_UI_VERSION CE_FROM_API_VERSION CE_FROM_UI_VERSION CE_BACKUP_PATH CE_RUN_ID
  CE_RUN_ID=$(rollback::_value "$ROLLBACK_FLAG" run_id)
  CE_API_VERSION=$(rollback::_value "$ROLLBACK_FLAG" api)
  CE_UI_VERSION=$(rollback::_value "$ROLLBACK_FLAG" ui)
  CE_FROM_API_VERSION=$(rollback::_value "$ROLLBACK_FLAG" from_api)
  CE_FROM_UI_VERSION=$(rollback::_value "$ROLLBACK_FLAG" from_ui)
  CE_BACKUP_PATH=$(rollback::_value "$ROLLBACK_FLAG" backup)
  components=$(rollback::_value "$ROLLBACK_FLAG" components)
  components="${components:-api ui}"

  log::step "Putting the previous version back"
  progress::set rolling_back "${reason:-An interrupted upgrade is undone}"
  if [[ ! -s "$ROLLBACK_DIR/clustereye-api" || ! -f "$ROLLBACK_DIR/web/index.html" || ! -f "$ROLLBACK_DIR/served" ]]; then
    log::err "$ROLLBACK_DIR is not complete"
    rollback::_explain_failure 0
    return 1
  fi

  # What is left of the new version, to make room.
  rollback::drop_package_files
  rm -rf -- "${BINARY_DEST}.new" "${FRONTEND_DEST}.new"

  # The old version is measured by what it served before the upgrade.
  api=$(rollback::_value "$ROLLBACK_DIR/served" api)
  ui=$(rollback::_value "$ROLLBACK_DIR/served" ui)

  # An API that already is the previous one and runs is left alone. The file
  # alone does not tell: a stop can have failed, so that the new one still runs.
  # One that was starting before the upgrade can have answered since.
  want="$api"
  if [[ "$api" == starting ]]; then want="$CE_FROM_API_VERSION"; fi
  if [[ "$components" == *api* ]] \
     && ! { cmp -s -- "$ROLLBACK_DIR/clustereye-api" "$BINARY_DEST" && [[ -n "$want" ]] && rollback::_stays_well "$want"; }; then
    start=1
    for i in 1 2 3; do
      if systemctl stop clustereye-api; then break; fi
      sleep 1
    done
    if systemctl is-active --quiet clustereye-api; then
      log::err "systemctl could not stop clustereye-api"
      bad=1
    else
      stopped=1
    fi
    rollback::_put "$ROLLBACK_DIR/clustereye-api" "$BINARY_DEST" || bad=1
  fi
  rollback::_put_ui || bad=1
  rollback::_keep_conf || bad=1
  while IFS= read -r file; do
    if [[ -e "$ROLLBACK_DIR/files/${file##*/}" || -L "$ROLLBACK_DIR/files/${file##*/}" ]]; then
      rollback::_put "$ROLLBACK_DIR/files/${file##*/}" "$file" || bad=1
    else
      rm -f -- "$file" || bad=1
    fi
  done < <(rollback::_files)

  if nginx::_run -t 2>/dev/null; then
    if systemctl is-active --quiet nginx; then systemctl reload nginx || bad=1; else systemctl start nginx || bad=1; fi
  else
    log::err "nginx does not accept its configuration; see: nginx -t"
    bad=1
  fi
  if [[ $stopped == 1 ]]; then rollback::_end_sessions; fi
  if [[ $start == 1 ]]; then verify::start_api || bad=1; fi

  # What was down before may be down again, but nothing else. An API that was not
  # known to be down gets the time that a slow start needs. One that was starting
  # may be starting again, but not crash, stop or answer that it is not healthy.
  local VERIFY_SLOW=1 starting=0 failed=0 down_api="" down_ui=""
  case "$api" in
    down) skip+=" api"; api="" VERIFY_SLOW=0; log::warn "The API did not work before the upgrade either" ;;
    starting) skip+=" api"; api="" starting=1; log::warn "The API had not answered before the upgrade either; it may still have been starting" ;;
  esac
  if [[ "$ui" == down ]]; then skip+=" ui"; ui=""; log::warn "nginx did not serve the UI before the upgrade either"; fi
  local VERIFY_RESTORING=1 VERIFY_NGINX_NOT VERIFY_SKIP=""
  VERIFY_NGINX_NOT=$(rollback::_value "$ROLLBACK_FLAG" nginx_id)
  if [[ -n "$skip" ]] && ! verify::upgrade "$api" "$ui"; then
    log::warn "$VERIFY_REASON"
    # One more look is not enough for an API that failed there: it may answer
    # between two crashes.
    if [[ $skip == *api* ]] && { [[ $VERIFY_API_OK == 0 ]] || ! verify::_api ""; }; then
      down_api="the API does not run"
      if [[ $starting == 1 ]]; then
        down_api="the API does not answer"
        [[ $VERIFY_STARTING == 1 ]] || failed=1
      fi
    fi
    if [[ $failed == 0 && $skip == *ui* ]] && ! verify::_ui ""; then down_ui="nginx does not serve the UI"; fi
    VERIFY_SKIP="$skip" VERIFY_SLOW=0   # it had its time
  fi
  if [[ $failed == 0 ]]; then
    if ! verify::upgrade "$api" "$ui"; then failed=1
    elif [[ $starting == 1 && -n "$down_api" ]] && ! rollback::_still_starting; then
      # It came up in the meantime, or crashed.
      down_api="" VERIFY_SKIP="${skip/ api/}"
      verify::upgrade "$api" "$ui" || failed=1
    fi
  fi
  down="$down_api${down_api:+${down_ui:+ and }}$down_ui"
  if [[ $failed == 1 ]]; then
    log::err "The previous version does not work: $VERIFY_REASON"
    verify::show_log
  elif [[ $bad == 0 ]]; then
    message="The previous version is running again"
    if [[ -n "$down" ]]; then message="The previous files are back, but ${down}, as before the upgrade"; fi
    progress::set rolled_back "${message}.${reason:+ Reason: $reason}"
    if rollback::finish || [[ $? == 2 ]]; then
      rollback::clean
      if [[ -n "$down" ]]; then log::err "$message"
      else log::ok "The previous version is back: api ${CE_FROM_API_VERSION:-unknown}, ui ${CE_FROM_UI_VERSION:-unknown}"; fi
      return 0
    fi
    log::err "Could not remove $ROLLBACK_FLAG"
  fi
  rollback::_explain_failure "$((1 - bad))"
  return 1
}

# Whether the API answers as <version> for a few seconds: one look would also take
# an API that is healthy only now and then, which a new start can repair.
rollback::_stays_well() { # <version>
  local i
  for i in 1 2 3 4 5; do
    [[ $i == 1 ]] || sleep 1
    verify::_api "$1" || return 1
  done
}

# Ends what the stopped API left running in the database. PostgreSQL notices only
# at the end of a statement that its client is gone: a long CREATE INDEX of the new
# version goes on, and the changes that the previous one makes at its start wait
# for its locks. Only sessions of the API's role, in its database, that do
# something; call it with the API stopped. Never fails: a warning.
rollback::_end_sessions() {
  local out end told=0 err="" BACKUP_REASON="" BACKUP_NOTE="" BACKUP_BIN BACKUP_CLIENTS BACKUP_ENV BACKUP_SERVER
  if ! backup::_find_clients || ! backup::_read_settings; then
    log::warn "It was not checked whether the stopped API left a change of the database running: ${BACKUP_REASON}"
    return 0
  fi
  end=$(( $(verify::_now) + 30 ))
  while :; do
    out=$(backup::_use_env && read_as clustereye 4096 15 "$BACKUP_BIN/psql" -XAtqw -v ON_ERROR_STOP=1 -d "$BACKUP_CONNINFO" -c "
      SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
       WHERE datname = 'clustereye' AND usename = current_user AND pid <> pg_backend_pid()
         AND state IS DISTINCT FROM 'idle'" 2>/dev/null) || out=""
    if [[ "$out" == 0 ]]; then
      [[ $told == 0 ]] || log::ok "They have ended"
      return 0
    elif ! [[ "$out" =~ ^[0-9]+$ ]]; then
      log::warn "It was not checked whether the stopped API left a change of the database running: the database on ${BACKUP_SERVER} could not be asked"
      return 0
    elif [[ $told == 0 ]]; then
      told=1
      log::info "The stopped API left ${out} sessions at work in the database. They are ended"
    fi
    if (( $(verify::_now) >= end )); then
      log::warn "${out} sessions that the stopped API left in the database did not end. The previous version may have to wait for them"
      return 0
    fi
    sleep 1
  done
}

# Removes the large files of the package. Its scripts stay as long as in-progress is
# there: after a power failure the server recovers with them.
rollback::drop_package_files() { rm -rf -- "${CE_UPGRADE_DIR}/package/api" "${CE_UPGRADE_DIR}/package/ui"; }

# Whether the API still runs without a restart and with its port closed, after a
# verify::upgrade that set VERIFY_STARTING.
rollback::_still_starting() {
  [[ "$(verify::_restarts)" == "$VERIFY_RESTARTS" ]] && verify::_running && ! verify::_port_open
}

# Keeps a copy of the installed clustereye.conf when neither the previous
# version nor this upgrade wrote it: an administrator can have changed it since.
# nginx loads only *.conf.
rollback::_keep_conf() {
  local kept
  [[ -f "$NGINX_CONF" ]] || return 0
  if [[ -z "$(head -c 65536 -- "$NGINX_CONF" | tr -d '\0[:space:]' | head -c 1)" ]]; then
    log::info "$NGINX_CONF is empty, as a power failure can leave it. The previous one is put back"
    return 0
  fi
  if cmp -s -- "$ROLLBACK_DIR/files/${NGINX_CONF##*/}" "$NGINX_CONF"; then return 0; fi
  if [[ "$(nginx::sum "$NGINX_CONF")" == "$(rollback::_value "$ROLLBACK_FLAG" nginx_sum)" ]]; then return 0; fi
  kept="${NGINX_CONF}.kept.$(date +%Y%m%d%H%M%S)"
  while [[ -e "$kept" || -L "$kept" ]]; do kept+="x"; done
  # On a full disk the file itself is moved; it is replaced in a moment.
  install -m 0600 -o root -g root -- "$NGINX_CONF" "$kept" && sync -- "$kept" \
    || { rm -f -- "$kept"; mv -T -- "$NGINX_CONF" "$kept" && chmod 0600 "$kept"; } \
    || { log::err "Could not keep a copy of $NGINX_CONF"; return 1; }
  log::warn "$NGINX_CONF was changed after the upgrade began. The changed file is kept in $kept"
}

# Replaces <dest> with a copy of <source> by renaming.
rollback::_put() { # <source> <dest>
  local tmp="$2.restore"
  mkdir -p -- "${2%/*}" && rm -rf -- "$tmp" && cp -a -- "$1" "$tmp" && rollback::_sync "$tmp" \
    && mv -fT -- "$tmp" "$2" && sync -- "${2%/*}" \
    || { log::err "Could not put $2 back"; rm -rf -- "$tmp"; return 1; }
}

# Also when the upgrade ended between the two renames of its own swap.
rollback::_put_ui() {
  local tmp="${FRONTEND_DEST}.restore" old="${FRONTEND_DEST}.old"
  { rm -rf -- "$tmp" "${FRONTEND_DEST}.new" && cp -a -- "$ROLLBACK_DIR/web" "$tmp" && rollback::_sync "$tmp"; } \
    || { log::err "Could not put the UI back"; rm -rf -- "$tmp"; return 1; }
  if [[ -e "$FRONTEND_DEST" || -L "$FRONTEND_DEST" ]]; then
    rm -rf -- "$old" && mv -T -- "$FRONTEND_DEST" "$old" || { log::err "Could not move the new UI aside"; return 1; }
  fi
  mv -T -- "$tmp" "$FRONTEND_DEST" && sync -- "${FRONTEND_DEST%/*}" || { log::err "Could not put the UI back"; return 1; }
  rm -rf -- "$old"
}

# Removes what an upgrade or a restore staged. Only with in-progress gone.
rollback::clean() {
  rm -rf -- "${BINARY_DEST}.new" "${BINARY_DEST}.restore" "${FRONTEND_DEST}.new" "${FRONTEND_DEST}.old" \
    "${FRONTEND_DEST}.restore" "${ROLLBACK_DIR}.new" "${ROLLBACK_DIR}.old" "${ROLLBACK_FLAG}.tmp" \
    "$(download::_versions_file).new" "${CE_UPGRADE_DIR}/status.json.done" "${CE_UPGRADE_DIR}/status.json.done.tmp"
}

# <files_back>: 1 when all files are the previous ones and only the check failed.
# Uses CE_BACKUP_PATH of the caller, and CE_RECOVER_COMMAND of upgrade.sh.
rollback::_explain_failure() {
  local backup="${CE_BACKUP_PATH:-}" command="${CE_RECOVER_COMMAND:-sudo ./upgrade.sh --recover}"
  # The scripts of a run from the UI are gone when it has ended, but not this copy.
  if [[ "${CE_UNATTENDED:-}" == 1 && -f "${CE_UPGRADE_DIR}/package/upgrade.sh" ]]; then command="sudo bash ${CE_UPGRADE_DIR}/package/upgrade.sh --recover"; fi
  progress::set failed "The previous version could not be put back. ClusterEye may be down; see the upgrade's output. Files of the previous version: $ROLLBACK_DIR" 4
  log::err "The previous version could not be put back. ClusterEye may be down."
  log::err "The previous version's files are in: $ROLLBACK_DIR"
  rollback::_show_backups "$backup"
  log::err "What to do next:"
  log::err "  1. See what is wrong:"
  log::err "       systemctl status clustereye-api nginx"
  log::err "       journalctl -u clustereye-api -n 100"
  log::err "       nginx -t"
  log::err "  2. Correct it and put the previous version back. This starts no upgrade:"
  log::err "       $command"
  if [[ "$1" == 1 ]]; then
    log::err "  3. The files of the previous version are all in place. To install a newer version over them instead:"
    log::err "       rm $ROLLBACK_FLAG"
    log::err "     and then run its upgrade command."
  fi
  log::err "The database was not changed back. If the log above complains about damaged or missing data, do not"
  log::err "start another upgrade. See \"Restore the database by hand\" in UPGRADE.md, which is next to upgrade.sh and at"
  log::err "https://archive.clustereye.com/deploy/standalone/UPGRADE.md"
}

# Lists the database backups. <backup>: that of the upgrade that failed.
rollback::_show_backups() { # <backup>
  local f first note made found=0
  if ! grep -q '^components=' "$ROLLBACK_FLAG" 2>/dev/null; then
    log::err "It is not known which database backup this upgrade made."
  elif [[ -z "$1" ]]; then
    log::err "This upgrade made no database backup."
  fi
  first=$(rollback::first_backup)
  for f in "$ROLLBACK_BACKUPS"/clustereye-*.dump; do
    [[ -f "$f" ]] || continue
    [[ $found == 1 ]] || log::err "Database backups:"
    found=1 note=""
    if [[ "$f" == "$first" ]]; then note=", before the first of the last attempts"; fi
    if [[ "$f" == "$1" ]]; then note+=", made by this upgrade"; fi
    made=$(rollback::_backup_time "$f") && made=$(date -u -d "@$made" '+%Y-%m-%d %H:%M UTC') || made="unknown date"
    log::err "  $f ($made$note)"
  done
  if [[ $found == 1 ]]; then
    log::err "If you have to restore, take the one from before the first attempt that failed. Normally this is the one"
    log::err "marked \"before the first of the last attempts\". Only if ClusterEye then ran for days without missing data,"
    log::err "take the newest one from before the next attempt."
  fi
}

# ── The first backup of a series ────────────────────────────
# A failed upgrade can have damaged the database, and then every later attempt
# backs up the damage. So the first backup of a series of attempts is kept in
# addition to the newest ones. A series ends with a successful upgrade of the
# API, or 24 hours after its last backup; the next backup starts a new one.
# first-backup (root only) has:
#   backup    the first of the series, empty after a success
#   api       the API installed then: after a success it differs, so the record
#             does not count even when that run was cut off before it was cleared
#   last      the backup made last
#   boot, up  the server's boot and uptime then: no changed clock affects these

# Prints the path of the first backup of the last series, or nothing after a
# success. When the record is lost, the dates of the backups tell the series.
rollback::first_backup() {
  local name
  if grep -q '^backup=' "$ROLLBACK_FIRST" 2>/dev/null; then
    name=$(rollback::_value "$ROLLBACK_FIRST" backup)
    [[ -n "$name" && "$(rollback::_value "$ROLLBACK_FIRST" api)" == "$(rollback::_series_api)" ]] || return 0
    if rollback::_is_backup "$name"; then printf '%s\n' "${ROLLBACK_BACKUPS}/$name"; return 0; fi
  fi
  rollback::_first_by_date
}

# Prints the path of the backup made last, or nothing.
rollback::last_backup() {
  local name f last=""
  name=$(rollback::_value "$ROLLBACK_FIRST" last)
  if rollback::_is_backup "$name"; then printf '%s\n' "${ROLLBACK_BACKUPS}/$name"; return 0; fi
  for f in "$ROLLBACK_BACKUPS"/clustereye-*.dump; do if [[ -f "$f" ]]; then last="$f"; fi; done
  [[ -z "$last" ]] || printf '%s\n' "$last"
}

# True when the last backup is older than 24 hours. While the server runs, its
# uptime tells that for sure. After a restart only the dates do: a clock that was
# set forward then ends the series too early.
rollback::series_over() {
  local last made up
  last=$(rollback::last_backup)
  [[ -n "$last" ]] || return 0
  if [[ "${last##*/}" == "$(rollback::_value "$ROLLBACK_FIRST" last)" \
        && "$(rollback::_value "$ROLLBACK_FIRST" boot)" == "$(rollback::_boot)" ]]; then
    up=$(rollback::_value "$ROLLBACK_FIRST" up)
    if [[ "$up" =~ ^[0-9]{1,12}$ ]]; then (( $(rollback::_uptime) - up > ROLLBACK_SERIES )); return; fi
  fi
  made=$(rollback::_backup_time "$last") || return 1
  (( $(date +%s) - made > ROLLBACK_SERIES ))   # a date in the future: false
}

# Records the first and the last backup of the series: paths, or "" "" after a
# success. On disk when this returns 0.
rollback::record_backups() { # <first> <last>
  local tmp="${ROLLBACK_FIRST}.tmp"
  { (umask 077; printf 'backup=%s\napi=%s\nlast=%s\nboot=%s\nup=%s\n' \
        "${1##*/}" "$(rollback::_series_api)" "${2##*/}" "$(rollback::_boot)" "$(rollback::_uptime)" > "$tmp") && sync -- "$tmp" \
      && mv -fT -- "$tmp" "$ROLLBACK_FIRST" && sync -- "$CE_UPGRADE_DIR"; } 2>/dev/null \
    || { rm -f -- "$tmp"; return 1; }
}

# For the end of a successful upgrade of the API. It deletes nothing; the next
# backup does, when it is complete.
rollback::end_series() { rollback::record_backups "" ""; }

# Without a record: goes back from the newest backup while the gaps are at most
# 24 hours. With a date in the future the clock was changed: then the oldest.
rollback::_first_by_date() {
  local files=() f i newer made now
  for f in "$ROLLBACK_BACKUPS"/clustereye-*.dump; do if [[ -f "$f" ]]; then files+=("$f"); fi; done
  [[ ${#files[@]} -gt 0 ]] || return 0
  now=$(date +%s); i=$((${#files[@]} - 1))
  newer=$(rollback::_backup_time "${files[i]}") && (( newer <= now )) || { printf '%s\n' "${files[0]}"; return 0; }
  while (( i > 0 )); do
    made=$(rollback::_backup_time "${files[i - 1]}") && (( newer - made <= ROLLBACK_SERIES )) || break
    newer=$made i=$((i - 1))
  done
  printf '%s\n' "${files[i]}"
}

rollback::_is_backup() { [[ "$1" =~ ^clustereye-[0-9A-Za-z.+-]+\.dump$ && -f "${ROLLBACK_BACKUPS}/$1" ]]; }

# Prints the seconds since 1970 that the name of a backup tells, or fails.
rollback::_backup_time() { # <path>
  [[ "${1##*/}" =~ ^clustereye-([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z- ]] || return 1
  date -u -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}" +%s 2>/dev/null
}

rollback::_series_api() { printf '%s' "${CE_FROM_API_VERSION-$(download::installed_version api)}"; }
rollback::_boot() { head -c 64 /proc/sys/kernel/random/boot_id 2>/dev/null || true; }
rollback::_uptime() {
  if [[ "${CE_TESTING:-}" == 1 && -n "${CE_UPTIME:-}" ]]; then printf '%s\n' "$CE_UPTIME"; else verify::_now; fi
}

# ── Interrupted runs ────────────────────────────────────────

rollback::interrupted() { [[ -e "$ROLLBACK_FLAG" ]]; }
