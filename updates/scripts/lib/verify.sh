#!/usr/bin/env bash
# verify.sh — Health checks after an installation or upgrade, and the summary.
# Needs common.sh, nginx.sh and, for upgrades, progress.sh.

# For install.sh: waits until the API is healthy, nginx serves the UI, and API
# calls and agents reach the API through nginx, with the limits of an upgrade.
# Returns 1 with VERIFY_REASON set when they do not. Needs verify::start_api before.
verify::wait() {
  log::step "Running health checks"
  VERIFY_PLAIN=1   # 0: the port without TLS does not answer

  # Old versions do not tell their version; then any answer counts.
  local api="${CE_API_VERSION:-}" ui="${CE_UI_VERSION:-}" VERIFY_PROXY=1
  if [[ -n "$api" ]] && ! download::is_api_version "$BINARY_DEST" "$api"; then
    log::warn "The API's binary does not tell its version, so that is not checked"
    api=""
  fi
  if [[ -n "$ui" ]] && ! download::is_ui_version "$FRONTEND_DEST" "$ui"; then
    log::warn "The UI does not tell its version, so that is not checked"
    ui=""
  fi
  verify::upgrade "$api" "$ui" || return 1
  log::ok "The API works, and nginx serves the UI and passes on API calls and agents"

  # Check nginx HTTP/h2c (if enabled); before 1.25.1 it speaks only h2c there
  local http_port="${CE_HTTP_PORT:-80}"
  if [[ "$http_port" != "none" && "$http_port" != "0" ]]; then
    if verify::_get --http2-prior-knowledge "http://127.0.0.1:${http_port}/" > /dev/null \
       || verify::_get "http://127.0.0.1:${http_port}/" > /dev/null; then
      log::ok "nginx HTTP (port $http_port) is responding"
    else
      VERIFY_PLAIN=0
      log::warn "nginx HTTP (port $http_port) is not responding; see /var/log/nginx/error.log"
      return 0
    fi
  fi
  log::ok "All health checks passed"
}

# Whether nginx reaches the API, for API calls and for agents; sets VERIFY_REASON.
# An upgrade does not ask: it does not change this, and must not fail for it.
verify::proxied() {
  local hint=""
  if nginx::selinux_blocks && [[ "$(getenforce)" == Enforcing ]]; then hint=". SELinux forbids it; run: setsebool -P $NGINX_SEBOOL 1"; fi
  verify::_site /health verify::_is_healthy "" -H 'CEFE: Yes' \
    || { VERIFY_REASON="nginx does not reach the API on port 8080${hint}"; return 1; }
  # Any call: the API answers also one that it does not know or allow.
  verify::_site /grpc.health.v1.Health/Check true "" -H 'Content-Type: application/grpc' --data-binary '' \
    || { VERIFY_REASON="nginx does not reach the API for agents on port 50051${hint}"; return 1; }
}
verify::_is_healthy() { [[ "$2" == *'"status":"ok"'* ]]; }

# ── Upgrades ────────────────────────────────────────────────

# The API writes "schema" there while it changes the database, then "starting".
readonly VERIFY_PHASE_FILE="/var/lib/clustereye/startup-phase"

# Starts the API for verify::upgrade.
verify::start_api() {
  # Its owner can put anything in the way; then only the time limit is shorter.
  (cd / && run_as --timeout 10 clustereye rm -f -- "$VERIFY_PHASE_FILE") 2>/dev/null \
    || log::warn "Could not remove $VERIFY_PHASE_FILE"
  systemctl reset-failed clustereye-api 2>/dev/null || true
  VERIFY_RESTARTS=$(verify::_restarts) VERIFY_STARTED=$(date +%s)
  systemctl start clustereye-api || { log::err "systemctl could not start clustereye-api"; return 1; }
}

# verify::upgrade <api> <ui>: waits until /health is ok, /version gives <api> and
# nginx's /version.json gives <ui>. An empty argument skips that comparison, but
# the component still has to answer. Returns 1 with VERIFY_REASON set when the
# API keeps crashing or time is up: 60 minutes for the database changes of a new
# version, 5 minutes for the rest. Nothing extends that, except that what works
# when time is up may still complete the 10 seconds it has to stay up.
# VERIFY_API_OK is 0 when the API was the reason. Tells every minute what it
# waits for.
#   VERIFY_RESTORING=1  5 minutes in all, whatever the phase file says
#   VERIFY_SLOW=1       with it: 30 minutes in all for an API that runs and has
#                       not answered yet, because old versions can read a large
#                       table at every start. From its first answer on, it has 5
#                       minutes for the rest, so at most 35 in all; when it
#                       starts again, only the 5 from the beginning count
#                       Then VERIFY_STARTING is 1 when the time was up and it
#                       still ran without a restart and without an open port
#   VERIFY_SKIP         "api", "ui" or both: not checked at all
#   VERIFY_PROXY=1      verify::proxied as well
#   VERIFY_NGINX_NOT    an id that nginx must not have loaded, see _nginx_has
verify::upgrade() {
  local limit schema_limit settle base now start deadline next=0 n state dead=0 good="" good_n=0 api_ok=0 in_schema=1 phase="" told=0 step shown="" message
  local slow=0 slow_limit tell next_tell what
  VERIFY_REASON="" VERIFY_STARTING=0
  limit=$(verify::_limit CE_VERIFY_LIMIT 300)
  schema_limit=$(verify::_limit CE_VERIFY_SCHEMA_LIMIT 3600)
  slow_limit=$(verify::_limit CE_VERIFY_SLOW_LIMIT 1800)
  settle=$(verify::_limit CE_VERIFY_SETTLE 10)   # it must stay up that long
  tell=$(verify::_limit CE_VERIFY_TELL 60)
  base="${VERIFY_RESTARTS:-$(verify::_restarts)}"
  start=$(verify::_now)
  deadline=$((start + schema_limit)) next_tell=$((start + tell))
  if [[ "${VERIFY_RESTORING:-0}" == 1 ]]; then
    in_schema=0 deadline=$((start + limit))
    if [[ "${VERIFY_SLOW:-0}" == 1 && "${VERIFY_SKIP:-}" != *api* ]]; then slow=1 deadline=$((start + slow_limit)); fi
  fi
  log::info "Waiting for ClusterEye to answer"

  while :; do
    n=0
    if [[ "${VERIFY_SKIP:-}" != *api* ]]; then n=$(verify::_restarts); fi
    if (( n < base )); then base=0; fi   # systemd starts counting again at a manual start
    if (( n - base >= 3 )); then
      VERIFY_API_OK=0 VERIFY_REASON="the API keeps crashing"
      return 1
    fi

    if verify::_check "$1" "$2"; then
      now=$(verify::_now)
      if [[ -n "$good" && $n != "$good_n" ]]; then
        good="" api_ok=0 VERIFY_REASON="the API does not stay up"
      fi
      if [[ -z "$good" ]]; then good=$now good_n=$n; fi
      if (( now - good >= settle )); then return 0; fi
    else
      now=$(verify::_now)
      good="" api_ok=$VERIFY_API_OK
      state=$(systemctl is-active clustereye-api 2>/dev/null || true)
      case "$state" in failed|inactive) dead=$((dead + 1)) ;; *) dead=0 ;; esac
      if [[ "${VERIFY_SKIP:-}" != *api* ]] && (( dead >= 3 )); then
        VERIFY_API_OK=0 VERIFY_REASON="the API service has stopped"
        return 1
      fi
      # Then systemd starts nothing any more.
      if [[ "$(systemctl is-system-running 2>/dev/null || true)" == stopping ]]; then
        VERIFY_API_OK=0 VERIFY_REASON="the server is shutting down"
        return 1
      fi
    fi

    # Left once and never entered again, so the end moves once, by one limit.
    if [[ $slow == 1 ]]; then
      if (( n != base )) || ! verify::_running; then
        slow=0 deadline=$((start + limit))
        if (( now >= deadline )); then VERIFY_REASON="the API does not stay up"; fi
      elif [[ $VERIFY_API_OK == 1 ]] || verify::_port_open; then
        # In full, also after an answer at the last moment.
        slow=0 deadline=$((now + limit))
      else
        VERIFY_REASON="the API runs but does not answer"
      fi
    fi

    if [[ $in_schema == 1 ]]; then
      phase=$(verify::_phase)
      if [[ $VERIFY_API_OK == 1 || ( -n "$phase" && "$phase" != schema ) ]]; then
        in_schema=0 deadline=$((now + limit))
      elif [[ "$phase" == schema && $told == 0 ]]; then
        told=1
        log::info "The API is changing the database. This can take up to $((schema_limit / 60)) minutes; do not interrupt it"
      fi
    fi
    step=check message="Waiting for the new version"
    if [[ "${VERIFY_RESTORING:-0}" == 1 ]]; then step=rolling_back message="Waiting for the previous version"
    elif [[ $in_schema == 1 && "$phase" == schema ]]; then step=schema message="Changing the database"; fi
    if [[ $step != "$shown" ]] || (( now >= next )); then   # now and then, as a sign of life
      shown=$step next=$((now + 10))
      progress::set "$step" "$message"
    fi
    if (( now >= next_tell )); then
      next_tell=$((now - (now - start) % tell + tell))
      what="${VERIFY_REASON:-ClusterEye is starting}"
      if [[ $step == schema ]]; then what="the API is changing the database, which can take up to $((schema_limit / 60)) minutes"
      elif [[ $slow == 1 ]]; then what+=" yet. With a large database that can take up to $((slow_limit / 60)) minutes"; fi
      log::info "Still waiting ($(( (now - start) / 60 )) min): $what"
    fi
    # Good since before the deadline: that ends with the settle time, or here.
    if (( now >= deadline )) && [[ -z "$good" || $good -ge $deadline ]]; then
      VERIFY_API_OK=$api_ok VERIFY_STARTING=$slow
      if [[ $slow == 1 ]]; then VERIFY_RESTARTS=$base; fi
      VERIFY_REASON="${VERIFY_REASON} (waited $(( (now - start) / 60 )) minutes)"
      return 1
    fi
    sleep 1
  done
}

# Seconds that a changed clock does not affect.
verify::_now() { local up; read -r up _ < /proc/uptime; printf '%s\n' "${up%.*}"; }

verify::_limit() { # <test variable> <default>
  if [[ "${CE_TESTING:-}" == 1 ]]; then printf '%s\n' "${!1:-$2}"; else printf '%s\n' "$2"; fi
}

verify::_restarts() {
  local n
  n=$(systemctl show -p NRestarts --value clustereye-api 2>/dev/null || true)
  if [[ "$n" =~ ^[0-9]+$ ]]; then printf '%s\n' "$n"; else echo 0; fi
}

# False when systemd says that the API's process is not there. When systemd does
# not answer, nothing is known: true.
verify::_running() {
  case "$(systemctl is-active clustereye-api 2>/dev/null || true)" in
    failed|inactive|activating|deactivating) return 1 ;;
  esac
}

# False only when nothing listens on the API's port: the API opens it at the end
# of its start.
verify::_port_open() {
  local rc=0
  curl -q -s --noproxy '*' --connect-timeout 3 --max-time 5 -o /dev/null http://127.0.0.1:8080/health < /dev/null 2>/dev/null || rc=$?
  [[ $rc != 7 ]]
}

# The phase file belongs to clustereye, so it can be anything, even endless.
verify::_phase() {
  { (cd / && read_as clustereye 16 5 head -c 16 -- "$VERIFY_PHASE_FILE") | tr -cd 'a-z'; } 2>/dev/null || true
}

# One look at everything. Sets VERIFY_API_OK, and VERIFY_REASON on failure.
verify::_check() {
  VERIFY_API_OK=0
  if [[ "${VERIFY_SKIP:-}" != *api* ]]; then verify::_api "$1" || return 1; fi
  VERIFY_API_OK=1
  if [[ "${VERIFY_SKIP:-}" != *ui* ]]; then
    verify::_ui "$2" || return 1
    if [[ -n "${VERIFY_NGINX_NOT:-}" ]] && verify::_nginx_has "$VERIFY_NGINX_NOT"; then
      VERIFY_REASON="nginx still runs with the new configuration; see its error log, and: systemctl restart nginx"
      return 1
    fi
  fi
  if [[ "${VERIFY_PROXY:-0}" == 1 ]]; then verify::proxied || return 1; fi
}

# The API behind it may be anything clustereye runs: its answers are compared
# and matched, nothing more. Sets VERIFY_API_SEEN.
verify::_api() { # <version, or "" for any>
  local body
  VERIFY_API_SEEN=""
  body=$(verify::_get http://127.0.0.1:8080/health) && verify::_is_healthy "" "$body" \
    || { VERIFY_REASON="the API does not report that it is healthy"; return 1; }
  body=$(verify::_get http://127.0.0.1:8080/version) || body=""
  VERIFY_API_SEEN=$(verify::_version "$body")
  [[ -z "$1" || "$VERIFY_API_SEEN" == "$1" ]] \
    || { VERIFY_REASON="the API reports version ${VERIFY_API_SEEN:-unknown} instead of $1"; return 1; }
}

# verify::_ui <version, or "" for any>: whether nginx serves that UI. Sets
# VERIFY_UI_SEEN.
verify::_ui() {
  local rc=0
  VERIFY_UI_SEEN=""
  verify::_site /version.json verify::_is_ui "$1" || rc=$?
  case $rc in
    0) return 0 ;;
    1) VERIFY_REASON="nginx serves UI version ${VERIFY_UI_SEEN:-unknown} instead of $1" ;;
    *) VERIFY_REASON="nginx does not serve the UI" ;;
  esac
  return 1
}
verify::_is_ui() { VERIFY_UI_SEEN=$(verify::_version "$2"); [[ -z "$1" || "$VERIFY_UI_SEEN" == "$1" ]]; }

# Whether the running nginx has loaded the configuration with this CE_NGINX_ID.
# A reload that fails, for example because a port is taken, is otherwise only
# in nginx's log: "nginx -t" and systemctl do not tell.
verify::_nginx_has() { verify::_site /nginx-config-id verify::_is_same "$1"; }
verify::_is_same() { [[ "$2" == "$1" ]]; }

# Waits for that after a reload; nginx tries for a few seconds to get a port.
verify::nginx_loaded() { # <id>
  local end
  end=$(( $(verify::_now) + $(verify::_limit CE_VERIFY_NGINX 30) ))
  until verify::_nginx_has "$1"; do
    (( $(verify::_now) < end )) || return 1
    sleep 0.2
  done
}

# verify::_site <path> <function> <argument> [<curl options>]: asks nginx for <path>, at the
# addresses and ports, and under the name, that the installed configuration has.
# Returns 0 as soon as <function> <argument> <body> accepts an answer, 1 when
# there were only others, 2 without any. Answers must come over TLS when there
# is a TLS port.
#   - The site is asked for by its server_name ("_"), because another site can
#     be the default one on the same port.
#   - A port without TLS speaks only h2c before nginx 1.25.1 ("listen 80 http2").
verify::_site() {
  local path="$1" accept="$2" arg="$3"; shift 3
  local block scheme addr port name value host kind opts body rc=2 listens
  listens=$(nginx::own_listens)
  while read -r block scheme addr port name value; do
    if [[ -z "$scheme" || ( $scheme == http && "$listens" == *" https "* ) ]]; then continue; fi
    case "$addr" in '*'|0.0.0.0) addr=127.0.0.1 ;; '[::]') addr='[::1]' ;; esac
    for host in "$name" "$addr"; do
      [[ "$host" == "$addr" || "$host" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || continue
      for kind in h2 h1; do
        opts=("$@" --connect-to "::${addr}:${port}")
        if [[ $scheme == https ]]; then opts+=(-k); fi
        if [[ $kind == h1 ]]; then opts+=(--http1.1)
        elif [[ $scheme == http ]]; then opts+=(--http2-prior-knowledge); fi
        if [[ " $value " == *" proxy_protocol "* ]]; then opts+=(--haproxy-protocol); fi
        body=$(verify::_get "${opts[@]}" "$scheme://${host}:${port}${path}") || continue
        rc=1
        if "$accept" "$arg" "$body"; then return 0; fi
        break
      done
    done
  done <<< "$listens"
  return $rc
}

# Prints the body of a 200 answer, at most 64 KiB; anything else is a failure.
# Without root's .curlrc and without a proxy, which servers without internet
# access often have in their environment.
verify::_get() {
  local out
  out=$(curl -q -s --noproxy '*' --connect-timeout 3 --max-time 10 -w '\n%{http_code}' "$@" \
    2>/dev/null < /dev/null | head -c 65536 | tr -d '\0') || return 1
  [[ "${out##*$'\n'}" == 200 ]] || return 1
  printf '%s\n' "${out%$'\n'*}"
}

verify::_version() { # <json>
  local re='"version"[[:space:]]*:[[:space:]]*"([0-9A-Za-z.+-]{1,64})"'
  if [[ "$1" =~ $re ]]; then printf '%s\n' "${BASH_REMATCH[1]}"; fi
}

# The end of the API's log, which tells why it does not start. The reason can be
# further up: SQL statements of many lines and systemd's own lines follow it. So
# the last errors since verify::start_api are shown first, unless they are among
# the last lines anyway. Errors are known by their level, not by the word: it is
# also in SQL statements that are logged.
verify::show_log() {
  local last errors line first=1 since dropped
  local level='^('$'\e''\[[0-9;]*m)*[0-9]{4}-[0-9-]+T[0-9:.]+(Z|[+-][0-9:]+)('$'\e''\[[0-9;]*m)* *\| *(ERROR|FATAL|PANIC) *\||^\{"level":"(error|fatal|panic)"|^(time=[^ ]+ +)?level=(error|fatal|panic) |^(panic|fatal error): '
  command -v journalctl >/dev/null || return 0
  if [[ -n "${VERIFY_STARTED:-}" ]]; then since=(--since "@$VERIFY_STARTED"); else since=(-b); fi
  last=$(timeout -k 5 30 journalctl -u clustereye-api -n 20 --no-pager -o cat 2>/dev/null < /dev/null | verify::_log_text || true)
  errors=$(timeout -k 5 60 journalctl -u clustereye-api "${since[@]}" --no-pager -o cat 2>/dev/null < /dev/null \
    | { LC_ALL=C grep -aE "$level" || true; } | tail -n 5 | verify::_log_text || true)
  while IFS= read -r line; do
    [[ -n "$line" && $'\n'"$last"$'\n' != *$'\n'"$line"$'\n'* ]] || continue
    if [[ $first == 1 ]]; then first=0; log::info "The last errors in the API's log since it was started:"; fi
    printf '%s\n' "$line" >&2 2>/dev/null || true
  done <<< "$errors"
  log::info "The last lines of the API's log:"
  printf '%s\n' "$last" >&2 2>/dev/null || true
  # journald tells it after its interval of 30 s. Old API versions log thousands of
  # lines at a start, and units of older installations have no limit of their own.
  dropped=$(timeout -k 5 30 journalctl -t systemd-journald "${since[@]}" --no-pager -o cat 2>/dev/null < /dev/null \
    | awk '/^Suppressed [0-9]+ messages from .*clustereye-api/ { n += $2 } END { if (n) print n }' || true)
  if [[ -n "$dropped" ]]; then
    log::warn "The log is not complete: journald dropped ${dropped} messages of the API, and the reason can be among them."
    log::warn "To get them all: systemctl edit clustereye-api, add the lines [Service] and LogRateLimitIntervalSec=0, then systemctl restart clustereye-api"
  fi
}

# Filters lines of the API's log for root's terminal: 400 characters each, no
# escapes, and no secrets: neither the values in secrets.env, also in capitals as
# the API's log writes them, or escaped as in JSON, nor what follows "password=" or
# "Bearer" or is in a URL.
verify::_log_text() {
  local text env line value escaped v
  text=$(cut -c 1-4000 | plain_text)
  env=$(secrets::_read 2>/dev/null) || env=""
  while IFS= read -r line; do
    [[ "${line%%=*}" =~ (PASS|SECRET|TOKEN|KEY|CREDENTIAL|DSN) && "$line" == *=* ]] || continue
    value="${line#*=}"
    if [[ ${#value} -ge 2 && ( "$value" == \"*\" || "$value" == \'*\' ) ]]; then value="${value:1:${#value}-2}"; fi
    [[ ${#value} -ge 6 ]] || continue
    escaped="${value//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    for v in "$escaped" "${escaped^^}" "$value" "${value^^}"; do text="${text//"$v"/***}"; done
  done <<< "$env"
  LC_ALL=C sed -E -e 's#(://[^:/@ ]*:)[^@ ]+@#\1***@#g' \
    -e 's/(bearer|basic) +[A-Za-z0-9._~+\/=-]{6,}/\1 ***/gI' \
    -e 's/((pass|password|passwd|secret|token|api_?key)(\\*["'\''])? *[=:] *)(\\+"([^"\\]|\\+[^"\\])*\\+"|"([^"\\]|\\.)*"|'\''[^'\'']*'\'')/\1***/gI' \
    -e 's/((pass|password|passwd|secret|token|api_?key)(\\*["'\''])? *[=:] *\\*["'\'']?)[^][ "'\''&,;)}\]+/\1***/gI' <<< "$text" | cut -c 1-400
}

verify::print_summary() {
  local port="${CE_PORT:-443}"
  local http_port="${CE_HTTP_PORT:-80}"
  local display_host="${CE_DOMAIN:-<your-server-ip>}"
  local initial_admin_password
  initial_admin_password=$(secrets::get CLUSTEREYE_INITIAL_ADMIN_PASSWORD 2>/dev/null || true)

  local port_suffix=""
  if [[ "$port" != "443" ]]; then
    port_suffix=":${port}"
  fi
  local http_suffix=""
  if [[ "$http_port" != "80" ]]; then
    http_suffix=":${http_port}"
  fi

  local notes="" note
  for note in ${EXTERNAL_NOTES[@]+"${EXTERNAL_NOTES[@]}"}; do notes+=$'\n'"  Attention:   ${note}"; done
  local plain_section=""
  if [[ "${VERIFY_PLAIN:-1}" == 0 ]]; then
    plain_section="
  Port ${http_port}, without TLS, does not answer: agents cannot use it. See /var/log/nginx/error.log"
  elif [[ "$http_port" != "none" && "$http_port" != "0" ]]; then
    plain_section="
  Plain UI:   http://${display_host}${http_suffix}
  Plain API:  http://${display_host}${http_suffix}  (header: CEFE: Yes)
  Plain gRPC: http://${display_host}${http_suffix}  (h2c, no TLS)"
  fi

  cat <<EOF

${BOLD}${GREEN}╔═══════════════════════════════════════════════════════════╗
║              ClusterEye Installation Complete              ║
╚═══════════════════════════════════════════════════════════╝${NC}

${BOLD}Access URLs:${NC}
  UI:    https://${display_host}${port_suffix}
  API:   https://${display_host}${port_suffix}  (header: CEFE: Yes)
  gRPC:  https://${display_host}${port_suffix}  (agent connections, same port)${plain_section}

${BOLD}Initial Login:${NC}
  Username: admin
  Password: ${initial_admin_password:-see CLUSTEREYE_INITIAL_ADMIN_PASSWORD in /etc/clustereye/secrets.env}
  (You will be asked to change it at first login.)

${BOLD}Versions:${NC}
  API:   v${CE_API_VERSION}
  UI:    v${CE_UI_VERSION}

${BOLD}Components:${NC}
  PostgreSQL:  ${CE_POSTGRES}
  InfluxDB:    ${CE_INFLUXDB}
  ClickHouse:  ${CE_CLICKHOUSE:-unknown}${notes}

${BOLD}Configuration Files:${NC}
  API Config:    /etc/clustereye/server.yml
  Secrets:       /etc/clustereye/secrets.env
  UI Config:     /usr/share/clustereye/web/config.js
  TLS Cert:      ${CE_NGINX_TLS_CERT:-$TLS_CERT}
  TLS Key:       ${CE_NGINX_TLS_KEY:-$TLS_KEY}
  nginx:         /etc/nginx/conf.d/clustereye.conf

${BOLD}DB/InfluxDB bilgilerini sonradan degistirmek icin:${NC}
  sudo nano /etc/clustereye/secrets.env
  sudo systemctl restart clustereye-api

${BOLD}Common Commands:${NC}
  Status:    sudo systemctl status clustereye-api
  Logs:      sudo journalctl -u clustereye-api -f
  Restart:   sudo systemctl restart clustereye-api
  nginx:     sudo systemctl status nginx

${BOLD}Upgrade:${NC}
  Read first:  https://archive.clustereye.com/deploy/standalone/UPGRADE.md
  Without internet, from an update package unpacked below /root (backs up the database first):
    sudo /root/ce-upgrade-X.Y.Z/upgrade.sh
  With internet, to the latest versions (makes no database backup):
    curl -fsSL https://archive.clustereye.com/deploy/standalone/upgrade.sh | sudo bash -s -- --yes

${BOLD}Uninstall:${NC}
  sudo ./uninstall.sh [--purge] [--purge-db] [--purge-influxdb]

EOF
}
