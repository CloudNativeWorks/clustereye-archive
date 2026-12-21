#!/usr/bin/env bash
# test-rollback-floor.sh — proves an older API release runs on the database
# schema a newer release leaves behind (the rollback case: the previous binary
# is put back, the database keeps the new schema).
#
# Starts an empty postgres:16 and runs OLD, then NEW, then OLD again against it,
# each until /health is ok and /version reports that release. After the last
# run it also logs in as the initial admin. Exit 0 when all of that holds.
#
# Usage: bash scripts/test-rollback-floor.sh <old-api> <new-api>
#   e.g. bash scripts/test-rollback-floor.sh 1.6.69 1.6.82
# Env:
#   API_BIN_DIR=<dir>  use <dir>/<version>/clustereye-api instead of downloading
#                      it with gh from CloudNativeWorks/clustereye-api
#   BREAK=1            negative check: drop the users table between the NEW and
#                      the last OLD run; the script must then exit non-zero
#                      (the API recreates the table, so the check compares
#                      the table's identity, not just the login)
#   WAIT_SECS=600      per-run limit for /health and /version
# Needs docker, and gh unless API_BIN_DIR is set. Runs on a build machine.
set -uo pipefail

OLD="${1:-}"; NEW="${2:-}"
[[ "$OLD" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "usage: $0 <old-api> <new-api>   (versions like 1.6.69)" >&2; exit 2; }
WAIT_SECS="${WAIT_SECS:-600}"
REPO="CloudNativeWorks/clustereye-api"

TMP="$(mktemp -d)"
RUN="ce-floor-$$-$(date +%s)"
NET="$RUN-net"; PG="$RUN-pg"; API="$RUN-api"
cleanup() {
  docker rm -f "$API" "$PG" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() { echo "FAIL: $*" >&2; exit 1; }

# Throwaway secrets, passed to containers by name so they never reach a
# command line or the output. JWT needs >= 32 chars, ENCRYPTION_KEY exactly 32.
rand() { openssl rand -hex "$1"; }
export JWT_SECRET_KEY API_SECRET_KEY ENCRYPTION_KEY DB_PASSWORD CLUSTEREYE_INITIAL_ADMIN_PASSWORD
JWT_SECRET_KEY="$(rand 32)"; API_SECRET_KEY="$(rand 32)"; ENCRYPTION_KEY="$(rand 16)"
DB_PASSWORD="$(rand 16)"; CLUSTEREYE_INITIAL_ADMIN_PASSWORD="$(rand 12)"
export POSTGRES_PASSWORD="$DB_PASSWORD"

fetch() { # version -> path of an executable binary
  local v="$1" dir
  if [[ -n "${API_BIN_DIR:-}" ]]; then
    [[ -f "$API_BIN_DIR/$v/clustereye-api" ]] || fail "$API_BIN_DIR/$v/clustereye-api not found"
    echo "$API_BIN_DIR/$v/clustereye-api"; return
  fi
  dir="$TMP/bin/$v"; mkdir -p "$dir"
  gh release download "v$v" --repo "$REPO" --pattern clustereye-api --dir "$dir" >/dev/null 2>&1 \
    || fail "could not download clustereye-api v$v"
  chmod 755 "$dir/clustereye-api"
  echo "$dir/clustereye-api"
}
OLD_BIN="$(fetch "$OLD")" || exit 1
NEW_BIN="$(fetch "$NEW")" || exit 1

# The API reads server.yml from its working directory; secrets and the
# database password come from the environment, as the installed service does.
mkdir -p "$TMP/work"
cat > "$TMP/work/server.yml" <<YML
server: {name: "ClusterEye"}
grpc: {address: ":50051"}
http: {address: ":8080"}
log: {level: "info", format: "text", output: "console"}
database: {host: "$PG", port: 5432, user: "postgres", password: "x", dbname: "clustereye", sslmode: "disable"}
influxdb: {enabled: false}
clickhouse: {enabled: false}
YML
chmod 755 "$TMP/work"; chmod 644 "$TMP/work/server.yml"

docker network create "$NET" >/dev/null || fail "could not create docker network"
docker run -d --name "$PG" --network "$NET" -e POSTGRES_PASSWORD -e POSTGRES_DB=clustereye \
  postgres:16 >/dev/null || fail "could not start postgres"
for _ in $(seq 1 60); do
  docker exec "$PG" pg_isready -U postgres -d clustereye >/dev/null 2>&1 && break; sleep 1
done
docker exec "$PG" pg_isready -U postgres -d clustereye >/dev/null 2>&1 || fail "postgres did not become ready"

in_api() { docker exec "$API" sh -c "$1"; }

# run_api <label> <version> <binary> [login]: start the binary on the shared
# database, wait for /health ok and /version == version, optionally log in.
run_api() {
  local label="$1" ver="$2" bin="$3" login="${4:-}" waited=0 body=""
  echo "==> $label: API $ver"
  docker run -d --name "$API" --network "$NET" --platform linux/amd64 \
    -v "$bin:/opt/clustereye-api:ro" -v "$TMP/work:/work" -w /work \
    -e JWT_SECRET_KEY -e API_SECRET_KEY -e ENCRYPTION_KEY -e DB_PASSWORD \
    -e CLUSTEREYE_INITIAL_ADMIN_PASSWORD \
    -e INFLUXDB_ENABLED=false -e CLICKHOUSE_ENABLED=false \
    alpine:3 /opt/clustereye-api >/dev/null || fail "$label: could not start container"
  local ok=0
  while (( waited < WAIT_SECS )); do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$API" 2>/dev/null)" != "true" ]]; then
      break
    fi
    body="$(in_api "wget -qO- --header 'CEFE: Yes' http://127.0.0.1:8080/health" 2>/dev/null || true)"
    if [[ "$body" == *'"ok"'* ]]; then
      body="$(in_api "wget -qO- --header 'CEFE: Yes' http://127.0.0.1:8080/version" 2>/dev/null || true)"
      [[ "$body" == *"\"version\":\"$ver\""* ]] && { ok=1; break; }
    fi
    sleep 2; waited=$((waited + 2))
  done
  if (( ! ok )); then
    echo "---- last 50 log lines of the $label run ($ver) ----" >&2
    docker logs --tail 50 "$API" >&2 2>&1
    fail "$label: API $ver did not report /health ok and version $ver within ${WAIT_SECS}s"
  fi
  echo "    healthy after ~${waited}s, version $ver, $(docker exec "$PG" psql -U postgres -d clustereye -Atqc \
    "SELECT count(*) FROM information_schema.columns WHERE table_schema='public'" 2>/dev/null) columns in the schema"
  if [[ "$login" == login ]]; then
    body="$(in_api "wget -qO- --header 'CEFE: Yes' --header 'Content-Type: application/json' \
      --post-data \"{\\\"username\\\":\\\"admin\\\",\\\"password\\\":\\\"\$CLUSTEREYE_INITIAL_ADMIN_PASSWORD\\\"}\" \
      http://127.0.0.1:8080/api/v1/login" 2>/dev/null || true)"
    if [[ "$body" != *'"token"'* ]]; then
      echo "---- last 50 log lines of the $label run ($ver) ----" >&2
      docker logs --tail 50 "$API" >&2 2>&1
      fail "$label: admin login failed on API $ver"
    fi
    echo "    admin login ok"
  fi
  docker rm -f "$API" >/dev/null 2>&1
}

run_api "1/3 old" "$OLD" "$OLD_BIN"
run_api "2/3 new" "$NEW" "$NEW_BIN"
# The API creates a missing users table (and a new admin) at startup, so a
# successful login alone cannot tell an intact schema from a rebuilt one. The
# table's identity (oid) is kept by every in-place change and lost on a rebuild.
users_oid() { docker exec "$PG" psql -U postgres -d clustereye -Atqc "SELECT 'users'::regclass::oid" 2>/dev/null; }
OID_BEFORE="$(users_oid)"
[[ -n "$OID_BEFORE" ]] || fail "users table missing after the new API run"
if [[ "${BREAK:-}" == 1 ]]; then
  echo "==> BREAK=1: dropping the users table"
  docker exec "$PG" psql -U postgres -d clustereye -v ON_ERROR_STOP=1 -qc 'SET client_min_messages=warning; DROP TABLE users CASCADE' >/dev/null 2>&1 \
    || fail "could not drop users"
fi
run_api "3/3 old again" "$OLD" "$OLD_BIN" login
[[ "$(users_oid)" == "$OID_BEFORE" ]] || fail "the users table was rebuilt, not kept, by the last run"

echo "PASS: API $OLD runs on the schema of API $NEW"
