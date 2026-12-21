#!/usr/bin/env bash
# secrets.sh — Generate and manage secrets for ClusterEye API

readonly SECRETS_FILE="/etc/clustereye/secrets.env"

secrets::generate() {
  log::step "Managing secrets"

  if [[ -f "$SECRETS_FILE" ]]; then
    log::info "Existing secrets.env found — preserving cryptographic keys"
    # Preserve existing keys, update DB/InfluxDB fields if needed
    return 0
  fi

  log::info "Generating new cryptographic keys..."

  local jwt_secret api_secret encryption_key
  jwt_secret=$(rand_hex 16)
  api_secret=$(rand_hex 16)
  encryption_key=$(rand_hex 16)

  write_as_clustereye "$SECRETS_FILE" 0600 <<EOF || die "Failed to write $SECRETS_FILE"
# ClusterEye API Secrets
# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)
# WARNING: Do not share or commit this file.

# Cryptographic keys (do not change after initial setup)
JWT_SECRET_KEY=${jwt_secret}
API_SECRET_KEY=${api_secret}
ENCRYPTION_KEY=${encryption_key}

# First login: user "admin" with this password (must be changed at first login)
CLUSTEREYE_INITIAL_ADMIN_PASSWORD=$(rand_hex 12)

# Agents must present their per-agent secret (fresh installs have no legacy agents)
CLUSTEREYE_ENFORCE_AGENT_AUTH=true

# Database connection
DB_HOST=
DB_PORT=5432
DB_USER=
DB_PASSWORD=
DB_NAME=clustereye
DB_SSLMODE=disable

# InfluxDB connection
INFLUXDB_ENABLED=false
INFLUXDB_URL=
INFLUXDB_TOKEN=
INFLUXDB_ORG=clustereye
INFLUXDB_BUCKET=clustereye

# ClickHouse connection (per-query metric store)
CLICKHOUSE_ENABLED=false
CLICKHOUSE_ADDR=
CLICKHOUSE_DATABASE=clustereye
CLICKHOUSE_USERNAME=clustereye
CLICKHOUSE_PASSWORD=
EOF

  log::ok "Secrets generated: $SECRETS_FILE"
}

# Update specific DB fields in secrets.env (atomic, preserves other fields)
secrets::write_db_fields() {
  local host="$1" port="$2" user="$3" password="$4" dbname="$5" sslmode="$6"

  secrets::set "DB_HOST" "$host"
  secrets::set "DB_PORT" "$port"
  secrets::set "DB_USER" "$user"
  secrets::set "DB_PASSWORD" "$password"
  secrets::set "DB_NAME" "$dbname"
  secrets::set "DB_SSLMODE" "$sslmode"
}

# Update InfluxDB fields in secrets.env
secrets::write_influxdb_fields() {
  local url="$1" token="$2" org="$3" bucket="$4" enabled="$5"

  secrets::set "INFLUXDB_URL" "$url"
  secrets::set "INFLUXDB_TOKEN" "$token"
  secrets::set "INFLUXDB_ORG" "$org"
  secrets::set "INFLUXDB_BUCKET" "$bucket"
  secrets::set "INFLUXDB_ENABLED" "$enabled"
}

# Update ClickHouse fields in secrets.env (per-query metric store).
# CLICKHOUSE_* env vars are honoured by the API (config.go), so this is
# the source of truth at runtime — server.yml carries the same values for
# operators reading the file but the env vars win when set.
secrets::write_clickhouse_fields() {
  local addr="$1" database="$2" username="$3" password="$4" enabled="$5"

  secrets::set "CLICKHOUSE_ADDR" "$addr"
  secrets::set "CLICKHOUSE_DATABASE" "$database"
  secrets::set "CLICKHOUSE_USERNAME" "$username"
  secrets::set "CLICKHOUSE_PASSWORD" "$password"
  secrets::set "CLICKHOUSE_ENABLED" "$enabled"
}

# secrets.env belongs to the unprivileged clustereye user, so it is read and
# written only as that user, and parsed, never sourced: a link, a FIFO or a
# $(command) planted in it must not reach root.
secrets::_read() {
  read_as clustereye 1048576 10 cat -- "$SECRETS_FILE" \
    || { log::err "Could not read $SECRETS_FILE as user clustereye"; return 1; }
}

# Prints the raw value after the first "=", without one pair of surrounding
# quotes. The last assignment wins, as in systemd. Nothing for a missing key;
# returns 1 when the file cannot be read.
secrets::get() {
  local key="$1" content line value=""
  content=$(secrets::_read) || return 1
  while IFS= read -r line; do
    if [[ "$line" == "${key}="* ]]; then value="${line#*=}"; fi
  done <<< "$content"
  if [[ ${#value} -ge 2 && ( "$value" == \"*\" || "$value" == \'*\' ) ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s\n' "$value"
}

# Prints a value as systemd gives it to the API: without spaces around it and one
# pair of quotes. Returns 1 when the file cannot be read.
secrets::stored() { # <key>
  local v
  v=$(secrets::get "$1") || return 1
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  if [[ ${#v} -ge 2 && ( "$v" == \"*\" || "$v" == \'*\' ) ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s\n' "$v"
}

secrets::die_unreadable() {
  log::err "$SECRETS_FILE must belong to the user clustereye. After a restore, or an edit as root, run:"
  getent passwd clustereye > /dev/null \
    || log::err "  useradd --system --user-group --home-dir /var/lib/clustereye --shell /usr/sbin/nologin clustereye"
  log::err "  chown -h clustereye:clustereye ${SECRETS_FILE%/*} $SECRETS_FILE"
  die "The settings of this server could not be read, so nothing was changed"
}

# For a second run of install.sh, when the stored settings are not those that it
# writes for a service it installs on this server: they stay, and replacing them
# by a new, empty service is refused.
secrets::stays_external() { # <name> <option> <its value> <key> <its value>
  local shown
  shown=$(sed 's#//[^/@]*@#//#' <<< "$5" | plain_text)   # no password of a URL
  if [[ "$3" == local ]]; then
    log::err "This server uses the $1 on ${shown} ($4 in $SECRETS_FILE), which install.sh did not set up here."
    log::err "--$2=local would install a new, empty one here and use that one instead."
    log::err "To keep the present one, leave out --$2=local. If you do want a new one, first make $4= empty in that file."
    die "Nothing was changed"
  fi
  [[ -n "$3" ]] || log::info "This server uses the external $1 on ${shown}, and that stays so"
}

# secrets::set <KEY> <value>: replaces or appends one value, atomically, and
# keeps every other line.
secrets::set() {
  local key="$1" value="$2" content line out="" found=0
  content=$(secrets::_read) || return 1
  while IFS= read -r line; do
    if [[ "$line" == "${key}="* ]]; then line="${key}=${value}"; found=1; fi
    out+="${line}"$'\n'
  done <<< "$content"
  if [[ $found == 0 ]]; then out+="${key}=${value}"$'\n'; fi
  printf '%s' "$out" | write_as_clustereye "$SECRETS_FILE" 0600 \
    || { log::err "Could not write $SECRETS_FILE as user clustereye"; return 1; }
}
