#!/usr/bin/env bash
# postgresql.sh — Install local PostgreSQL or configure external connection

readonly PG_MAJOR="16"
# The extensions that the API creates at its start, in database/init.go there. It
# cannot run without pg_trgm; pgcrypto it only needs before PostgreSQL 13. Prints
# "missing:" and the names of those that the server does not offer.
readonly PG_EXTENSIONS_SQL="SELECT 'missing:' || coalesce(string_agg(e.name, ', '), '')
  FROM (VALUES ('pg_trgm', 990000), ('pgcrypto', 130000)) AS e (name, before)
 WHERE current_setting('server_version_num')::int < e.before
   AND NOT EXISTS (SELECT 1 FROM pg_available_extensions a WHERE a.name = e.name)"

postgresql::setup() {
  log::step "Configuring PostgreSQL"

  case "$CE_POSTGRES" in
    local)    postgresql::_install_local ;;
    external) postgresql::_configure_external ;;
    *) die "Invalid --postgres value: $CE_POSTGRES (expected: local|external)" ;;
  esac
}

# Prints the path of a PostgreSQL tool. PATH comes first: on Debian that is
# pg_wrapper, which finds the right cluster.
postgresql::_tool() { # <name>
  local dir
  type -P "$1" && return 0
  dir=$(pg::dirs "$1" | sort -V | tail -n 1)
  [[ -n "$dir" ]] || return 1
  printf '%s\n' "$dir/$1"
}

# ── An installed server keeps its database ──────────────────

# Decides between a local and an external PostgreSQL when --postgres was not
# given, and sets CE_POSTGRES_KEEP=1 when the settings in secrets.env stay.
# Refuses what would replace them by accident. Changes nothing on the server.
postgresql::choose_mode() {
  local host="" port user dbname sslmode
  CE_POSTGRES_KEEP=0
  case "$CE_POSTGRES" in
    ""|local|external) ;;
    *) die "Invalid --postgres value: $CE_POSTGRES (expected: local|external)" ;;
  esac
  if [[ -f "$SECRETS_FILE" ]]; then
    { host=$(secrets::stored DB_HOST) && port=$(secrets::stored DB_PORT) && user=$(secrets::stored DB_USER) \
        && dbname=$(secrets::stored DB_NAME) && sslmode=$(secrets::stored DB_SSLMODE); } || secrets::die_unreadable
  fi
  case "${host,,}" in
    ""|change_me) CE_POSTGRES="${CE_POSTGRES:-local}"; return 0 ;;   # nothing to keep
  esac
  if postgresql::_is_ours; then CE_POSTGRES="${CE_POSTGRES:-local}"
  else
    secrets::stays_external PostgreSQL postgres "$CE_POSTGRES" DB_HOST "$host${port:+, port $port}"
    CE_POSTGRES=external
  fi
  if [[ "$CE_POSTGRES" != external || ( -n "$CE_POSTGRES_HOST" && -n "$CE_POSTGRES_PASSWORD" ) ]]; then return 0; fi
  [[ "$CE_POSTGRES_OPTIONS" != 1 ]] \
    || die "To change the database settings of this server, give both --postgres-host and --postgres-password, and the other --postgres options that you need. Without any of them the present settings stay. Nothing was changed"
  CE_POSTGRES_KEEP=1
  if [[ "${dbname:-clustereye}" != clustereye ]]; then
    log::warn "DB_NAME=$(plain_text <<< "$dbname") in $SECRETS_FILE has no effect: the API always uses the database \"clustereye\" on that server"
  fi
}

# Uses the variables of choose_mode. True for what _install_local writes, also when
# it was cut off in between (then the last values are empty). Anything else on
# this host is a tunnel, a pgbouncer or a PostgreSQL of the administrator's.
postgresql::_is_ours() {
  case "${host,,}" in localhost|localhost.localdomain|127.[0-9]*|::1|'[::1]'|/*) ;; *) return 1 ;; esac
  [[ "${port:-5432}" == 5432 && "${user:-clustereye}" == clustereye && "${dbname:-clustereye}" == clustereye \
     && "${sslmode:-disable}" == disable ]]
}

# ── Before anything is installed ────────────────────────────

# Can ClusterEye work with the external server? Refuses only what is certain. TLS
# is a warning at most: the API's library takes certificates from other places
# than psql, and the checks at the end use the API itself. A client is installed
# for this when there is none; upgrades need one for the backup as well.
postgresql::check_external() {
  local host="$CE_POSTGRES_HOST" port="$CE_POSTGRES_PORT" user="$CE_POSTGRES_USER" password="$CE_POSTGRES_PASSWORD" sslmode="${CE_POSTGRES_SSLMODE:-disable}"
  local psql err out detail server nothing="Nothing of ClusterEye was installed or changed" sure=1
  [[ "$CE_POSTGRES" == external ]] || return 0
  if [[ "${CE_POSTGRES_KEEP:-0}" == 1 ]]; then
    { host=$(secrets::stored DB_HOST) && port=$(secrets::stored DB_PORT) && user=$(secrets::stored DB_USER) \
        && password=$(secrets::stored DB_PASSWORD) && sslmode=$(secrets::stored DB_SSLMODE); } || die "$nothing"
    port="${port:-5432}"
    # systemd can read these differently.
    if [[ "$password" == *[\\\"\'[:space:]]* || "$password" != "$(secrets::get DB_PASSWORD)" ]]; then sure=0; fi
  fi
  case "$sslmode" in
    disable|require|verify-ca|verify-full|"") ;;
    *) die "The API does not support the SSL mode \"$(plain_text <<< "$sslmode")\", only disable, require, verify-ca and verify-full. $nothing" ;;
  esac
  if [[ "${CE_POSTGRES_KEEP:-0}" == 0 && ( -z "$host" || -z "$password" ) ]] || [[ "$host" == CHANGE_ME || "$password" == CHANGE_ME ]]; then return 0; fi
  log::step "Checking the external PostgreSQL"
  server=$(plain_text <<< "${host}, port ${port}")
  if [[ -z "$user" || -z "$password" || -z "$sslmode" ]]; then   # the API then takes them from server.yml
    log::warn "PostgreSQL on ${server} was not checked, because not all DB_ values are in $SECRETS_FILE. It must offer the extension pg_trgm"
    return 0
  fi
  if ! psql=$(postgresql::_tool psql); then
    log::info "Installing the PostgreSQL client"
    case "$CE_OS_FAMILY" in
      debian) (apt::install postgresql-client) || true ;;
      rhel)   dnf install -y -q postgresql || true ;;
    esac
    hash -r
    if ! psql=$(postgresql::_tool psql); then
      log::warn "PostgreSQL on ${server} could not be checked without psql. It must offer the extension pg_trgm"
      return 0
    fi
  fi

  err=$(mktemp)
  out=$(postgresql::_ask_external "$psql" 2> "$err") || out=""
  detail=$(head -c 4096 "$err" | plain_text | { grep -v '\[ERR\]' || true; } | tr -s '[:space:]' ' ')
  rm -f "$err"
  detail="${detail% }"
  case "$out" in
    missing:) log::ok "PostgreSQL on ${server} has what ClusterEye needs"; return 0 ;;
    missing:*)
      log::err "PostgreSQL on ${server} does not offer: $(plain_text <<< "${out#missing:}")"
      log::err "On the database server, install the contrib package of its PostgreSQL version (postgresql${PG_MAJOR}-contrib"
      log::err "for PostgreSQL ${PG_MAJOR} of PGDG on RHEL). In a managed service, allow the extension in its settings."
      die "ClusterEye needs these extensions. $nothing" ;;
  esac
  # A host can have several addresses, and each of them its own error.
  case "$detail" in
    *"password authentication failed"*) ;;
    *pg_hba.conf*) sure=1 ;;
    *FATAL:*) sure=0 ;;   # one of them answered, for example "too many connections"
    *SSL*|*certificate*) sure=0 ;;
    *"Connection refused"*|*"timeout expired"*|*"timed out"*|*"No route to host"*|*"Network is unreachable"*|*"could not translate host name"*) sure=1 ;;
    *) sure=0 ;;
  esac
  detail="as user $(plain_text <<< "$user"): ${detail:-no answer within 30 seconds}"
  [[ $sure == 0 ]] || die "Could not use PostgreSQL on ${server} ${detail}. $nothing"
  log::warn "PostgreSQL on ${server} could not be checked ${detail}"
  log::warn "The installation goes on, and the checks at its end show whether the API can use it. It must offer the extension pg_trgm"
}

# For check_external, with its variables. They go through the environment: the
# password must not be in "ps".
#   - On an installed server psql runs as clustereye, who can write the stored
#     settings, and with the certificates that they name for the API.
#   - Otherwise it runs as root, but without root's own certificates.
postgresql::_ask_external() ( # <psql>
  local v ca none=/nonexistent
  for v in ${!PG@}; do
    [[ "$v" == PG_* ]] || unset "$v"   # root's own settings, not ours
  done
  export LC_ALL=C HOME=$none PGHOST="$host" PGPORT="$port" PGUSER="$user" PGPASSWORD="$password" \
    PGSSLMODE="$sslmode" PGDATABASE=postgres PGCONNECT_TIMEOUT=10 PGGSSENCMODE=disable \
    PGSSLCERT=$none PGSSLKEY=$none PGSSLROOTCERT=$none PGSSLCRL=$none
  # Like the API, trust the system's authorities, and look at them only for verify-*.
  if [[ "$sslmode" == verify-* ]]; then
    for ca in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
      if [[ -e "$ca" ]]; then PGSSLROOTCERT="$ca"; break; fi
    done
  fi
  cd /
  if [[ ! -f "$SECRETS_FILE" ]]; then
    timeout -k 5 30 "$1" -XAtqw -v ON_ERROR_STOP=1 -c "$PG_EXTENSIONS_SQL" < /dev/null | head -c 4096
    return
  fi
  HOME=/var/lib/clustereye
  unset PGSSLCERT PGSSLKEY   # like the API, then from .postgresql there
  for v in PGSSLROOTCERT PGSSLCERT PGSSLKEY; do
    ca=$(secrets::stored "$v") || return 1
    if [[ -n "$ca" ]]; then export "$v=$ca"; fi
  done
  read_as clustereye 4096 30 "$1" -XAtqw -v ON_ERROR_STOP=1 -c "$PG_EXTENSIONS_SQL"
)

# False, with VERIFY_REASON set, while the API has only placeholders to connect with.
postgresql::configured() {
  local host="$CE_POSTGRES_HOST" password="$CE_POSTGRES_PASSWORD"
  [[ "$CE_POSTGRES" == external ]] || return 0
  if [[ "${CE_POSTGRES_KEEP:-0}" == 1 ]]; then
    host=kept password=$(secrets::stored DB_PASSWORD) || password=""
    if [[ "$password" != CHANGE_ME ]]; then return 0; fi
    password=""
  fi
  if [[ -n "$host" && -n "$password" ]]; then return 0; fi
  VERIFY_REASON="the settings of the external PostgreSQL are missing. Run this again with --postgres-host and --postgres-password, or replace CHANGE_ME in ${SECRETS_FILE} and run: systemctl restart clustereye-api"
  return 1
}

postgresql::_add_pgdg_debian() {
  local list=/etc/apt/sources.list.d/pgdg.list
  local setup_script=/usr/share/postgresql-common/pgdg/apt.postgresql.org.sh
  local codename
  codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
  [[ -n "$codename" ]] || die "Cannot detect Debian/Ubuntu codename for PGDG repo."

  if [[ -f "$list" ]] && postgresql::_pgdg_repo_reachable; then
    return 0
  fi

  log::info "Adding PGDG apt repository via official setup script..."
  apt::install postgresql-common ca-certificates curl gnupg lsb-release

  if [[ ! -x "$setup_script" ]]; then
    die "PGDG setup script not found at $setup_script (postgresql-common install failed?)"
  fi

  # -y: non-interactive (do NOT use -i, which requires -v VERSION)
  # It calls apt itself, which takes the time limit from APT_CONFIG.
  local apt_conf
  apt_conf=$(mktemp) || die "Could not create a temporary file"
  echo 'DPkg::Lock::Timeout "60";' > "$apt_conf"
  APT_CONFIG="${APT_CONFIG:-$apt_conf}" apt::_run "$setup_script" -y || apt::fail "PGDG repository setup failed"
  rm -f "$apt_conf"

  # Fallback: PGDG drops EOL distros from the main mirror (e.g. focal after
  # 2025-04). The official script still writes apt.postgresql.org, but apt-get
  # update will 404. Switch to apt-archive.postgresql.org which keeps EOL dists.
  if ! postgresql::_pgdg_repo_reachable; then
    log::warn "PGDG main mirror has no '${codename}-pgdg' (likely EOL) — switching to apt-archive"
    sed -i 's|//apt\.postgresql\.org|//apt-archive.postgresql.org|g' "$list"
    if ! postgresql::_pgdg_repo_reachable; then
      apt::fail "Neither apt.postgresql.org nor apt-archive.postgresql.org has '${codename}-pgdg'. Upgrade the OS or pin a different PG_MAJOR."
    fi
    log::ok "Using PGDG archive mirror for ${codename}-pgdg"
  fi
}

postgresql::_pgdg_repo_reachable() {
  # Refresh only the pgdg list and look for failures on the pgdg lines
  apt::get update \
    -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/pgdg.list \
    -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0 || return 1
  ! grep -qE '^(E|Err):.*pgdg' <<< "$APT_OUT"
}

postgresql::_add_pgdg_rhel() {
  local rhel_major
  rhel_major=$(rpm -E '%{rhel}' 2>/dev/null || echo "")
  [[ -n "$rhel_major" ]] || die "Cannot detect RHEL major version for PGDG repo."

  if rpm -q pgdg-redhat-repo &>/dev/null; then
    return 0
  fi

  log::info "Adding PGDG dnf repository (rhel=$rhel_major)..."
  dnf install -y -q \
    "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${rhel_major}-x86_64/pgdg-redhat-repo-latest.noarch.rpm"
  dnf -qy module disable postgresql 2>/dev/null || true
}

postgresql::_install_local() {
  log::info "Installing local PostgreSQL ${PG_MAJOR}..."

  case "$CE_OS_FAMILY" in
    debian)
      postgresql::_add_pgdg_debian
      apt::install "postgresql-${PG_MAJOR}" "postgresql-client-${PG_MAJOR}"
      # Ensure a cluster exists (e.g. after purge+reinstall)
      if [[ ! -d "/var/lib/postgresql/${PG_MAJOR}/main" ]]; then
        log::info "Creating PostgreSQL ${PG_MAJOR} cluster..."
        pg_createcluster "$PG_MAJOR" main --start 2>/dev/null || true
      fi
      CE_PG_SERVICE="postgresql"
      ;;
    rhel)
      postgresql::_add_pgdg_rhel
      # -contrib has the extensions; Debian's server package has them itself.
      dnf install -y -q "postgresql${PG_MAJOR}-server" "postgresql${PG_MAJOR}" "postgresql${PG_MAJOR}-contrib"
      if [[ ! -f "/var/lib/pgsql/${PG_MAJOR}/data/PG_VERSION" ]]; then
        "/usr/pgsql-${PG_MAJOR}/bin/postgresql-${PG_MAJOR}-setup" initdb 2>/dev/null || true
      fi
      CE_PG_SERVICE="postgresql-${PG_MAJOR}"
      ;;
  esac

  systemctl enable "$CE_PG_SERVICE" 2>/dev/null
  systemctl start "$CE_PG_SERVICE" 2>/dev/null

  # Wait for PostgreSQL to be ready
  local retries=0 isready psql missing
  hash -r
  isready=$(postgresql::_tool pg_isready) && psql=$(postgresql::_tool psql) \
    || die "pg_isready or psql was not found, although PostgreSQL ${PG_MAJOR} was installed"
  while ! sudo -u postgres "$isready" -q 2>/dev/null; do
    retries=$((retries + 1))
    if [[ $retries -ge 60 ]]; then
      log::err "PostgreSQL failed to start after 60s"
      log::err "$(systemctl status "${CE_PG_SERVICE:-postgresql}" 2>&1 | head -20)"
      die "PostgreSQL failed to start — check: journalctl -u ${CE_PG_SERVICE:-postgresql}"
    fi
    sleep 1
  done
  log::info "PostgreSQL is ready (waited ${retries}s)"
  missing=$(sudo -u postgres "$psql" -XAtq -d postgres -c "$PG_EXTENSIONS_SQL") || die "Could not query PostgreSQL"
  [[ "$missing" == missing: ]] \
    || die "This PostgreSQL does not offer the extensions that ClusterEye needs (${missing}). Is another PostgreSQL running on port 5432?"

  # Generate password
  local db_password
  db_password=$(rand_hex 16)

  # Escape single quotes for SQL safety
  local escaped_password="${db_password//\'/\'\'}"

  # Create user and database (idempotent)
  sudo -u postgres "$psql" -v ON_ERROR_STOP=0 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'clustereye') THEN
    CREATE ROLE clustereye WITH LOGIN SUPERUSER PASSWORD '${escaped_password}';
  ELSE
    ALTER ROLE clustereye WITH LOGIN SUPERUSER PASSWORD '${escaped_password}';
  END IF;
END
\$\$;

SELECT 'CREATE DATABASE clustereye OWNER clustereye'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'clustereye')\gexec
SQL

  # Ensure pg_hba.conf allows md5 auth for clustereye user
  postgresql::_configure_hba

  # Reload PostgreSQL to apply pg_hba changes
  systemctl reload "${CE_PG_SERVICE:-postgresql}"

  # Write credentials to secrets.env
  secrets::write_db_fields "localhost" "5432" "clustereye" "$db_password" "clustereye" "disable"

  log::ok "Local PostgreSQL configured (user=clustereye, db=clustereye)"
}

postgresql::_configure_hba() {
  local hba_file=""

  # Find pg_hba.conf location (varies by distro)
  if [[ "$CE_OS_FAMILY" == "debian" ]]; then
    hba_file="/etc/postgresql/${PG_MAJOR}/main/pg_hba.conf"
    [[ -f "$hba_file" ]] || hba_file=$(find /etc/postgresql -name pg_hba.conf -type f 2>/dev/null | head -1)
  else
    hba_file="/var/lib/pgsql/${PG_MAJOR}/data/pg_hba.conf"
  fi

  if [[ -z "$hba_file" || ! -f "$hba_file" ]]; then
    log::warn "Could not locate pg_hba.conf, skipping HBA configuration"
    return 0
  fi

  # Add md5 auth for clustereye user if not already present
  if ! grep -q "clustereye" "$hba_file" 2>/dev/null; then
    # Insert before the first existing rule
    sed -i "/^# IPv4 local connections/a host    clustereye      clustereye      127.0.0.1/32            md5" "$hba_file" 2>/dev/null || \
      echo "host    clustereye      clustereye      127.0.0.1/32            md5" >> "$hba_file"
    log::info "Added pg_hba.conf entry for clustereye"
  fi
}

postgresql::_configure_external() {
  if [[ "${CE_POSTGRES_KEEP:-0}" == 1 ]]; then
    log::ok "The database settings in $SECRETS_FILE stay as they are"
    return 0
  fi
  local host="${CE_POSTGRES_HOST:-CHANGE_ME}"
  local port="${CE_POSTGRES_PORT:-5432}"
  local user="${CE_POSTGRES_USER:-postgres}"
  local password="${CE_POSTGRES_PASSWORD:-CHANGE_ME}"
  local dbname=clustereye   # the API uses no other one
  local sslmode="${CE_POSTGRES_SSLMODE:-disable}"

  secrets::write_db_fields "$host" "$port" "$user" "$password" "$dbname" "$sslmode"

  if [[ "$host" == "CHANGE_ME" || "$password" == "CHANGE_ME" ]]; then
    log::warn "External PostgreSQL: placeholder values written to $SECRETS_FILE"
    log::warn "Update DB_HOST and DB_PASSWORD in $SECRETS_FILE before starting the service"
  else
    log::ok "External PostgreSQL configured (host=$host, db=$dbname)"
  fi
}
