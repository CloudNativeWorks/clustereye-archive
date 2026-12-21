#!/usr/bin/env bash
# backup.sh — Back up the ClusterEye database before an upgrade.
# Needs common.sh, secrets.sh, download.sh, verify.sh, progress.sh and rollback.sh. Call it with the
# upgrade lock held.
#
# A backup holds every table, but only the definition of those in
# backup-exclude.txt. It is made to repair a damaged upgrade; it is not a full
# disaster-recovery copy.
#
# Restore into a new database, and keep the damaged one under another name.
# F is the backup. BIN is the directory of the pg_dump that made it; both are
# printed when it is made. Another version may not read the file. Run as root in
# bash. UPGRADE.md explains each step; keep the commands the same there.
# Do not leave out runuser: the backup's content is not trusted.
# Only for a database on another server, write "nobody" for "postgres" after each
# runuser -u, and first run this with the name of an administrator there:
#   export PGHOST=<server> PGPORT=5432 PGUSER=<administrator> HOME=/
# HOME: libpq fails on a certificate directory it may not open, as in /root.
# The commands:
#   cd /
#   systemctl stop clustereye-api
#   runuser -u postgres -- "$BIN/createdb" -T template0 -O clustereye clustereye_restore
#   runuser -u postgres -- "$BIN/pg_restore" --exit-on-error -d clustereye_restore < "$F"
#   runuser -u postgres -- "$BIN/psql" -Xq -d postgres -c 'ALTER DATABASE clustereye RENAME TO clustereye_damaged; ALTER DATABASE clustereye_restore RENAME TO clustereye'
#   systemctl start clustereye-api
# The exchange is one transaction. Without a database "clustereye" the API would
# create an empty one, so do not start it before the exchange has succeeded.
# When that pg_dump was newer than the server, its pg_restore sets a parameter
# the server may not know ("transaction_timeout"). Then use this command in
# place of the pg_restore line; it must end without an error as well:
#   set -o pipefail; runuser -u postgres -- "$BIN/pg_restore" -f - < "$F" | sed '1,50{/^SET transaction_timeout = 0;$/d;}' | runuser -u postgres -- "$BIN/psql" -Xq -o /dev/null -v ON_ERROR_STOP=1 -d clustereye_restore

readonly BACKUP_DIR="${CE_UPGRADE_DIR}/backups"
readonly BACKUP_EXCLUDE_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/backup-exclude.txt"
readonly BACKUP_KEEP=2   # and the first of the series, see rollback.sh: at most one more
readonly BACKUP_RESERVE=$((1024 * 1024 * 1024))   # disk space a backup leaves free
readonly BACKUP_LIMIT=$((3 * 60 * 60))   # seconds, for a run that nobody watches
# The API uses this database whatever DB_NAME says (its InitDatabase). The rest
# notices a server that is gone: 10 s to connect, about 60 s later on.
readonly BACKUP_CONNINFO="dbname=clustereye connect_timeout=10 keepalives_idle=30 keepalives_interval=10 keepalives_count=3"

# backup::check: returns 0 when a backup can be made, else 1 with the reason on
# stdout, in one line.
backup::check() {
  backup::_prepare || { printf '%s\n' "$BACKUP_REASON"; return 1; }
}

# backup::run: makes a backup, sets CE_BACKUP_PATH and keeps the newest
# BACKUP_KEEP and the first one of this series of attempts. Otherwise prints why, leaves no file behind and returns 1.
# After HUP, INT or TERM it returns 129, 130 or 143: the caller must then stop,
# even where it may go on without a backup. CE_BACKUP_PATH tells whether the
# backup was finished before the signal (set) or given up (empty). The caller's
# own traps for these are put back, but not run. A signal the caller ignores
# stays ignored.
backup::run() {
  local rc=0 saved sig
  CE_BACKUP_PATH=""
  backup::_prepare || { log::err "No database backup was made: ${BACKUP_REASON}"; return 1; }
  [[ -z "$BACKUP_NOTE" ]] || log::warn "$BACKUP_NOTE"

  # Bash runs a trap only when the current command has ended, so the dump runs
  # in the background and _dump looks at BACKUP_SIGNAL.
  BACKUP_SIGNAL=""
  saved=$(trap -p HUP INT TERM)
  for sig in HUP INT TERM; do
    # shellcheck disable=SC2064
    [[ "$saved" == *"trap -- '' SIG${sig}"* ]] || trap "BACKUP_SIGNAL=$sig" "$sig"
  done
  backup::_create || rc=1
  trap - HUP INT TERM
  eval "$saved"
  case "$BACKUP_SIGNAL" in
    HUP) rc=129 ;;
    INT) rc=130 ;;
    TERM) rc=143 ;;
  esac
  return "$rc"
}

# Finds the tools, reads the connection settings and checks versions and space.
# On failure BACKUP_REASON says why.
backup::_prepare() {
  BACKUP_REASON="" BACKUP_NOTE="" BACKUP_EXCLUDE=()
  local name
  while IFS= read -r name; do
    [[ -n "$name" && "$name" != \#* ]] || continue
    [[ "$name" =~ ^[a-z_][a-z0-9_]*$ ]] || { BACKUP_REASON="Invalid table name in ${BACKUP_EXCLUDE_FILE}"; return 1; }
    BACKUP_EXCLUDE+=("$name")
  done < "$BACKUP_EXCLUDE_FILE" || { BACKUP_REASON="Could not read ${BACKUP_EXCLUDE_FILE}"; return 1; }

  backup::_find_clients || return 1
  backup::_read_settings || return 1
  backup::_examine_database || return 1
  backup::_check_space
}

# Fills BACKUP_CLIENTS with "<major * 1000 + minor> <version> <directory>" of
# each PostgreSQL client and sets BACKUP_BIN to the newest, for the first query.
backup::_find_clients() {
  local dir dirs out best=0 v found=0
  BACKUP_BIN="" BACKUP_CLIENTS=()
  mapfile -t dirs < <(pg::dirs pg_dump)
  for dir in "${dirs[@]}"; do
    found=1
    [[ -x "$dir/psql" && -x "$dir/pg_restore" ]] || continue
    out=$(cd / && read_as clustereye 4096 10 "$dir/pg_dump" --version 2>/dev/null) || continue
    [[ "$out" =~ \(PostgreSQL\)\ ([0-9]{1,3})(\.([0-9]{1,3}))? ]] || continue
    v=$(( 10#${BASH_REMATCH[1]} * 1000 + 10#${BASH_REMATCH[3]:-0} ))
    BACKUP_CLIENTS+=("$v ${BASH_REMATCH[1]}${BASH_REMATCH[2]} $dir")
    if (( v > best )); then best=$v BACKUP_BIN="$dir"; fi
  done
  [[ -z "$BACKUP_BIN" ]] || return 0
  BACKUP_REASON="pg_dump was not found on this server; install the PostgreSQL client of the database server's version"
  [[ $found == 0 ]] || BACKUP_REASON="pg_dump on this server does not work, or has no psql and pg_restore next to it"
  return 1
}

# Sets BACKUP_BIN to the client for a server of major version <server>: the same
# major version, whose backup that server's tools can restore, else the next
# newer one. pg_dump refuses a server newer than itself.
backup::_choose_client() {
  local server="$1" c v version dir best=0 newest=0 newest_version=""
  BACKUP_BIN="" BACKUP_MADE_WITH=""   # the second is a message for the admin
  for c in "${BACKUP_CLIENTS[@]}"; do
    read -r v version dir <<< "$c"
    if (( v > newest )); then newest=$v newest_version=$version; fi
    (( v / 1000 >= server )) || continue
    if [[ -z "$BACKUP_BIN" ]] || (( v / 1000 < best / 1000 || ( v / 1000 == best / 1000 && v > best ) )); then
      best=$v BACKUP_BIN="$dir" BACKUP_MADE_WITH="pg_dump ${version}"
      if (( v / 1000 > server )); then
        BACKUP_MADE_WITH+=", which is newer than the database server, PostgreSQL ${server}. A restore then needs another command, see UPGRADE.md, also at https://archive.clustereye.com/deploy/standalone/UPGRADE.md"
      fi
    fi
  done
  [[ -z "$BACKUP_BIN" ]] || return 0
  BACKUP_REASON="pg_dump ${newest_version} is older than the database server, PostgreSQL ${server}; install the PostgreSQL ${server} client"
  return 1
}

# Reads the DB_* values into BACKUP_ENV. They come from a file that an
# unprivileged user can write. So they reach the PostgreSQL tools as environment
# variables only, which cannot turn into options or further settings, and only
# with plain characters. The defaults are those of secrets::generate.
backup::_read_settings() {
  local host port user password dbname sslmode bad="" v file ca=/nonexistent
  # In variables: unquoted in [[ =~ ]], bash would expand the "$-" in the last.
  local name='^[A-Za-z0-9_][A-Za-z0-9_.-]*$' ipv6='^[0-9A-Fa-f]*:[0-9A-Fa-f:.]*(%[A-Za-z0-9_.-]+)?$' dir='^/[A-Za-z0-9_./-]+$' role='^[A-Za-z0-9_][A-Za-z0-9_.@$-]*$'
  { host=$(secrets::get DB_HOST) && port=$(secrets::get DB_PORT) && user=$(secrets::get DB_USER) \
      && password=$(secrets::get DB_PASSWORD) && dbname=$(secrets::get DB_NAME) \
      && sslmode=$(secrets::get DB_SSLMODE); } 2>/dev/null \
    || { BACKUP_REASON="Could not read ${SECRETS_FILE} as user clustereye"; return 1; }
  port="${port:-5432}" sslmode="${sslmode:-disable}"

  [[ ${#host} -le 255 && ( "$host" =~ $name || "$host" =~ $ipv6 || "$host" =~ $dir ) ]] || bad=DB_HOST
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || bad="${bad:-DB_PORT}"
  [[ ${#user} -le 63 && "$user" =~ $role ]] || bad="${bad:-DB_USER}"
  case "$sslmode" in
    disable|allow|prefer|require|verify-ca|verify-full) ;;
    *) bad="${bad:-DB_SSLMODE}" ;;
  esac
  [[ -z "$bad" ]] || { BACKUP_REASON="$bad in ${SECRETS_FILE} is missing or not valid"; return 1; }
  if [[ -n "$dbname" && "$dbname" != clustereye ]]; then
    BACKUP_NOTE="DB_NAME in ${SECRETS_FILE} is ignored: the API always uses the database \"clustereye\", which is backed up"
  fi

  BACKUP_SERVER="$host, port $port"
  # HOME: libpq fails on a certificate directory it may not open, as in /root.
  BACKUP_ENV=("HOME=/var/lib/clustereye" "PGHOST=$host" "PGPORT=$port" "PGUSER=$user" "PGPASSWORD=$password" "PGSSLMODE=$sslmode")
  # The certificates as in postgresql::_ask_external: what secrets.env names for
  # the API, read by the tools as clustereye, else the system's authorities, and
  # none at all when the API would not look at them either.
  if [[ "$sslmode" == verify-* ]]; then
    ca=""
    for file in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
      if [[ -e "$file" && ! -e /var/lib/clustereye/.postgresql/root.crt ]]; then ca="$file"; break; fi
    done
  fi
  BACKUP_ENV+=("PGSSLCRL=/nonexistent" ${ca:+"PGSSLROOTCERT=$ca"})
  for v in PGSSLROOTCERT PGSSLCERT PGSSLKEY; do
    file=$(secrets::stored "$v" 2>/dev/null) || { BACKUP_REASON="Could not read ${SECRETS_FILE} as user clustereye"; return 1; }
    if [[ -n "$file" ]]; then BACKUP_ENV+=("$v=$file"); fi
  done
}

# For a subshell: the environment of the PostgreSQL tools, without any libpq
# setting of root's.
backup::_use_env() {
  local v
  for v in ${!PG@}; do
    [[ "$v" == PG_* ]] || unset "$v"
  done
  export "${BACKUP_ENV[@]}"
  cd /
}

# Sets BACKUP_NEEDED and chooses the client.
backup::_examine_database() {
  local list out err detail server
  printf -v list "'%s'," "${BACKUP_EXCLUDE[@]}"
  err=$(mktemp) || { BACKUP_REASON="Could not create a temporary file"; return 1; }
  # Without indexes (a dump holds only their definition).
  out=$(backup::_use_env && read_as clustereye 4096 30 "$BACKUP_BIN/psql" -XAtqw -v ON_ERROR_STOP=1 -d "$BACKUP_CONNINFO" -c "
    SELECT current_setting('server_version_num') || '|' || coalesce(sum(pg_table_size(c.oid)), 0)
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.relkind = 'r' AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
       AND NOT (n.nspname = 'public' AND c.relname IN (${list%,}))" 2> "$err") || out=""
  detail=$(grep -v '\[ERR\]' "$err" | tr -s '[:space:]' ' ' || true)
  rm -f "$err"
  if ! [[ "$out" =~ ^([0-9]{5,7})\|([0-9]{1,17})$ ]]; then
    detail="${detail:-no answer within 30 seconds}"
    BACKUP_REASON="The database on ${BACKUP_SERVER} could not be read: ${detail:0:400}"
    return 1
  fi
  server=$(( BASH_REMATCH[1] / 10000 ))
  BACKUP_NEEDED=$(( BASH_REMATCH[2] + BACKUP_RESERVE ))
  backup::_choose_client "$server"
}

# Earlier backups count as used: they are removed only after the new one is
# complete. Partial files of a run that was cut off are removed now.
backup::_check_space() {
  local first
  { install -d -m 0755 "$CE_UPGRADE_DIR" && install -d -m 0700 -o root -g root "$BACKUP_DIR" \
      && rm -f "${BACKUP_DIR:?}"/clustereye-*.partial; } 2>/dev/null \
    || { BACKUP_REASON="Could not write to ${BACKUP_DIR}"; return 1; }
  backup::_read_free || { BACKUP_REASON="Could not determine the free space of ${BACKUP_DIR}"; return 1; }
  if (( BACKUP_FREE < BACKUP_NEEDED )); then
    BACKUP_REASON="Not enough free space on ${BACKUP_MOUNT} for the database backup: $(backup::_size "$BACKUP_NEEDED" up) needed, $(backup::_size "$BACKUP_FREE" down) free"
    rollback::series_over || first=$(rollback::first_backup)
    [[ -z "${first:-}" ]] || BACKUP_REASON+=". Do not delete ${first}, the backup from before the first attempt"
    return 1
  fi
}

# Sets BACKUP_FREE and BACKUP_MOUNT, the filesystem that holds the backups.
backup::_read_free() {
  read -r BACKUP_FREE BACKUP_MOUNT < <(df -B1 --output=avail,target -- "$BACKUP_DIR" 2>/dev/null | tail -n 1) \
    && [[ "$BACKUP_FREE" =~ ^[0-9]+$ ]] || return 1
  if [[ "${CE_TESTING:-}" == 1 ]]; then BACKUP_FREE="${CE_BACKUP_FREE_BYTES:-$BACKUP_FREE}"; fi
}

backup::_size() { numfmt --to=iec-i --suffix=B --round="${2:-nearest}" "$1"; }

# Makes the backup under a temporary name, checks it, renames it, prunes.
backup::_create() {
  local version stamp final partial work first="" last rc=0
  version="${CE_FROM_API_VERSION:-$(download::installed_version api)}"
  [[ "$version" =~ $VERSION_PATTERN ]] || version=unknown
  while stamp=$(date -u +%Y%m%dT%H%M%SZ); compgen -G "${BACKUP_DIR}/clustereye-${stamp}-*" >/dev/null; do sleep 1; done
  final="${BACKUP_DIR}/clustereye-${stamp}-api${version}.dump"
  partial="${final}.partial"
  work=$(mktemp -d) || { log::err "Could not create a temporary directory"; return 1; }

  BACKUP_END=""
  if [[ "${CE_UNATTENDED:-}" == 1 ]]; then BACKUP_END=$(( $(verify::_now) + $(verify::_limit CE_BACKUP_LIMIT "$BACKUP_LIMIT") )); fi
  log::info "Backing up the database to ${final}"
  last=$(rollback::last_backup)   # later the new one is the last
  rollback::series_over || first=$(rollback::first_backup)
  backup::_dump "$work" "$partial" && backup::_verify "$partial" || rc=1
  if [[ $rc == 0 ]]; then backup::_store "$partial" "$final" || rc=1; fi
  rm -rf "$work"
  rm -f "$partial"
  if [[ $rc != 0 ]]; then
    [[ -z "$BACKUP_SIGNAL" ]] || log::err "The database backup was interrupted"
    return 1
  fi
  # From here on it is finished, whatever signal still comes.
  CE_BACKUP_PATH="$final"
  # Recorded on disk before anything is deleted.
  if rollback::record_backups "${first:-$final}" "$final"; then
    backup::_prune "$last" "${first:-$final}"
  else
    log::warn "Could not write $ROLLBACK_FIRST, so no old backup is deleted"
  fi
  log::ok "Database backup: ${final} ($(backup::_size "$(stat -c %s "$final")"))"
  log::info "It was made with ${BACKUP_MADE_WITH}"
  log::info "To restore it, use the tools of that version: BIN=${BACKUP_BIN}"
}

# True at the end of the time for a backup, with a message.
backup::_too_long() {
  [[ -n "$BACKUP_END" ]] && (( $(verify::_now) >= BACKUP_END )) || return 1
  log::err "The backup was stopped: it took longer than $((BACKUP_LIMIT / 3600)) hours, the limit for an upgrade from the UI. Start the upgrade on the server instead, where there is no limit, or make a backup of your own"
}

# Gives the backup its name once it is on disk, so that it is whole also after a
# power failure. Flushing can take long, so it runs in the background.
backup::_store() { # <partial file> <final file>
  local job late=0
  if [[ -z "$BACKUP_SIGNAL" ]]; then
    sync -- "$1" 2>/dev/null &
    job=$!
    while [[ -z "$BACKUP_SIGNAL" ]] && job_runs "$job"; do
      if backup::_too_long; then late=1; break; fi
      sleep 0.2 || true
    done
    # Not waited for after a signal: the kernel may not let go of it yet.
    if job_runs "$job"; then disown "$job"; kill -KILL "$job" 2>/dev/null || true; fi
  fi
  [[ -z "$BACKUP_SIGNAL" && $late == 0 ]] || return 1
  wait "$job" && mv -fT "$1" "$2" || { log::err "Could not store $2"; return 1; }
}

# pg_dump writes into a pipe, and root's side of it writes the file. So that
# user holds no descriptor of the backup, through which it could change it
# later, and cannot fill the disk.
backup::_dump() { # <work dir> <partial file>
  local work="$1" partial="$2" t writer reader rc=0 reader_rc=0 held=0 full=0 late=0 size next=$((SECONDS + 10)) reader_gone="" i
  local max=$((BACKUP_FREE - BACKUP_RESERVE)) args=(-Fc --lock-wait-timeout=60s --no-password)
  for t in "${BACKUP_EXCLUDE[@]}"; do args+=("--exclude-table-data=public.$t"); done
  { mkfifo -m 0600 "$work/pipe" && (umask 077; : > "$partial"); } 2>/dev/null \
    || { log::err "Could not create ${partial}"; return 1; }

  head -c "$((max + 1))" < "$work/pipe" > "$partial" 2>/dev/null &
  reader=$!
  ( backup::_use_env
    run_as --pid-file "$work/pid" clustereye "$BACKUP_BIN/pg_dump" "${args[@]}" -d "$BACKUP_CONNINFO" \
      > "$work/pipe" 2> "$work/err" || exit $? ) &
  writer=$!

  while [[ -z "$BACKUP_SIGNAL" ]] && job_runs "$writer"; do
    sleep 0.5 || true
    if backup::_too_long; then late=1; break; fi
    # Without a reader (disk full, or too much data) pg_dump ends by itself.
    if ! job_runs "$reader"; then
      reader_gone="${reader_gone:-$SECONDS}"
      (( SECONDS - reader_gone < 10 )) || break
    fi
    if (( SECONDS >= next )); then
      next=$((SECONDS + 10))
      if backup::_read_free && (( BACKUP_FREE < BACKUP_RESERVE )); then full=1; break; fi
      size="Backing up the database: $(backup::_size "$(stat -c %s "$partial")") written"
      progress::set backup "$size"
      if [[ -t 1 ]]; then log::info "$size"; fi
    fi
  done
  backup::_stop "$writer" "$work/pid"
  wait "$writer" 2>/dev/null || rc=$?

  # Only a process that pg_dump left behind can keep the pipe open now.
  for ((i = 0; i < 20; i++)); do
    [[ -z "$BACKUP_SIGNAL" ]] && job_runs "$reader" || break
    sleep 0.5 || true
  done
  if job_runs "$reader"; then held=1; kill -KILL "$reader" 2>/dev/null || true; fi
  wait "$reader" 2>/dev/null || reader_rc=$?

  [[ -z "$BACKUP_SIGNAL" && $late == 0 ]] || return 1
  size=$(stat -c %s "$partial") || return 1
  if [[ $full == 1 ]]; then
    log::err "Not enough free space on ${BACKUP_MOUNT}: the backup was stopped with $(backup::_size "$BACKUP_FREE" down) free, to keep $(backup::_size "$BACKUP_RESERVE")"
  elif [[ $held == 1 ]]; then
    log::err "The backup is not complete: a process of user clustereye kept it open"
  elif (( size > max )); then
    log::err "The backup was stopped: it would not leave $(backup::_size "$BACKUP_RESERVE") of free space on the disk"
  elif [[ $reader_rc != 0 ]]; then
    log::err "The backup could not be written to ${BACKUP_DIR} (disk full?)"
  elif [[ $rc != 0 ]]; then
    cat "$work/err" >&2
    log::err "pg_dump failed (exit $rc)"
  else
    return 0
  fi
  return 1
}

# Ends a dump that still runs. TERM makes runuser end pg_dump, after 2 s with
# KILL, and pg_dump cancel its query. CONT is for a child that suspended itself
# and runuser with it; runuser then misses the first TERM, so both are repeated.
# While the job runs, the process in the pid file is its own: run_as empties the
# file when that process has ended.
backup::_stop() { # <job> <pid file of run_as>
  local i
  for ((i = 0; i < 25; i++)); do
    job_runs "$1" || return 0
    if (( i % 8 == 0 )) && [[ -s "$2" ]]; then
      kill -CONT "$(< "$2")" 2>/dev/null || true
      kill -TERM "$(< "$2")" 2>/dev/null || true
    fi
    sleep 0.2 || true
  done
  if job_runs "$1"; then kill -KILL "$(< "$2")" 2>/dev/null || true; fi
}

# The content comes from the unprivileged user, so root does not parse it.
backup::_verify() {
  [[ -s "$1" ]] && (cd / && run_as --stdin --timeout 60 clustereye "$BACKUP_BIN/pg_restore" --list < "$1" > /dev/null) \
    || { log::err "The backup cannot be read back"; return 1; }
}

# Keeps the new backup, the one made before it and <first>, whatever the clock
# said. A date in the future means that the clock was changed, so that the order
# is not certain: then it deletes nothing that is within the limit.
backup::_prune() { # <last before the new one> <first>
  local f i kept=0 made now others=()
  now=$(date +%s)
  for f in "$BACKUP_DIR"/clustereye-*.dump; do
    [[ -f "$f" ]] || continue
    if made=$(rollback::_backup_time "$f") && (( made <= now )); then :; else now=0; fi
    if [[ "$f" == "$CE_BACKUP_PATH" || "$f" == "$1" || "$f" == "$2" ]]; then kept=$((kept + 1)); else others+=("$f"); fi
  done
  i=${#others[@]}
  while (( i > 0 )); do
    i=$((i - 1))
    if [[ $now == 0 ]] && (( kept <= BACKUP_KEEP )); then kept=$((kept + 1)); continue; fi
    rm -f -- "${others[i]}" || log::warn "Could not remove the old backup ${others[i]}"
  done
}
