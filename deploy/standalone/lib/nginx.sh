#!/usr/bin/env bash
# nginx.sh — Install, configure, and manage nginx reverse proxy. Needs tls.sh.

readonly NGINX_CONF="/etc/nginx/conf.d/clustereye.conf"
# Root-owned: nginx reads its configuration as root, and /etc/clustereye belongs
# to the unprivileged clustereye user.
readonly NGINX_INC_DIR="/etc/nginx/clustereye"
readonly NGINX_LOCATIONS_INC="${NGINX_INC_DIR}/nginx-locations.inc"
readonly NGINX_SECURITY_HEADERS_INC="${NGINX_INC_DIR}/nginx-security-headers.inc"
readonly NGINX_MARKER="/var/lib/clustereye/.nginx-installed-by-ce"

nginx::setup() {
  log::step "Configuring nginx"
  nginx::_install_package
  nginx::_allow_api
  nginx::_render_locations
  nginx::_render_security_headers
  nginx::_render_conf
  nginx::_disable_default_site
  nginx::_restore_labels
  nginx::_validate
  nginx::_enable_and_reload
  log::ok "nginx configured and running"
}

# Re-render the ClusterEye nginx files on an existing install (upgrade.sh):
# no package install, no default-site changes, and a graceful reload instead
# of a restart — the listen ports are unchanged, so reload is safe here.
nginx::refresh() {
  log::step "Refreshing nginx configuration"
  nginx::_render_locations
  nginx::_render_security_headers
  # The includes first: when nginx has the new id, they are on disk as well.
  sync -- "$NGINX_LOCATIONS_INC" "$NGINX_SECURITY_HEADERS_INC" "$NGINX_INC_DIR"
  nginx::_render_conf
  nginx::_validate
  systemctl reload nginx
  log::ok "nginx configuration refreshed"
}

# Removes the includes earlier versions kept in /etc/clustereye. Call it only
# when an upgrade has succeeded: restoring the previous version needs them.
# An administrator can have changed them, so root keeps a copy where nginx never
# looks: always, because which texts earlier versions wrote is not known for sure.
# They are in a folder of clustereye's, so that user reads them, and no links.
nginx::remove_legacy_includes() {
  local name file dir="" used=""
  for name in nginx-locations.inc nginx-security-headers.inc; do
    if [[ -e "/etc/clustereye/$name" || -L "/etc/clustereye/$name" ]]; then used=1; fi
  done
  [[ -n "$used" ]] || return 0
  # A site of the administrator's can include them, and nginx would not start again.
  if ! used=$(nginx::_legacy_in_use); then
    log::warn "The old nginx includes stay in /etc/clustereye: \"nginx -T\" fails, so it is not known whether nginx still uses them"
    return 0
  elif [[ -n "$used" ]]; then
    log::warn "nginx still uses $used, so the old includes stay in /etc/clustereye. The unprivileged user clustereye can change them. In your own nginx files, include those in $NGINX_INC_DIR instead"
    return 0
  fi
  for name in nginx-locations.inc nginx-security-headers.inc; do
    file="/etc/clustereye/$name"
    if [[ -f "$file" && ! -L "$file" ]]; then
      if [[ -z "$dir" ]]; then
        dir="${CE_UPGRADE_DIR}/nginx-includes-$(date +%Y%m%d%H%M%S)"
        while [[ -e "$dir" ]]; do dir+="x"; done
        mkdir -p -- "$CE_UPGRADE_DIR" && mkdir -m 0700 -- "$dir" \
          || { log::warn "Could not create $dir, so the old nginx includes stay in /etc/clustereye"; return 0; }
      fi
      if ! (umask 077; cd / && read_as clustereye 1048576 10 dd "if=$file" iflag=nofollow,nonblock status=none > "$dir/$name") \
         || ! sync -- "$dir/$name"; then
        rm -f -- "$dir/$name"
        log::warn "Could not keep a copy of $file, so it stays there. nginx does not use it any more"
        continue
      fi
    fi
    rm -f -- "$file" || log::warn "Could not remove $file, which nginx does not use any more"
  done
  [[ -n "$dir" ]] || return 0
  if rmdir -- "$dir" 2>/dev/null; then return 0; fi
  sync -- "$dir" "$CE_UPGRADE_DIR" || true
  log::info "The old nginx includes of /etc/clustereye are kept in $dir. nginx does not use them. If you had changed them, make your changes again in $NGINX_INC_DIR"
}

# ── ClusterEye's server blocks ──────────────────────────────
# An administrator can have other sites in clustereye.conf, also before ours. So
# the block is chosen once, by nginx::_own_blocks, for everything that is taken
# over from that file: ports and addresses, certificate and names.

# Prints each directive of the installed configuration on one line, without
# comments: "name arguments", "name arguments {" for a block and "}" for its end.
# Quotes and backslashes stay, and what they protect is no end; white space in
# quotes is printed as the character \001.
nginx::_statements() {
  [[ -f "$NGINX_CONF" ]] || return 0
  LC_ALL=C awk '
    { text = text $0 "\n" }
    END {
      n = length(text); fresh = 1
      for (i = 1; i <= n; i++) {
        c = substr(text, i, 1)
        if (c == "\\") { printf "%s%s", c, substr(text, ++i, 1); fresh = 0; continue }
        if (c == "$" && substr(text, i + 1, 1) == "{") { printf "${"; i++; fresh = 0; continue }
        if (quote) { if (c == quote) quote = ""; else if (c ~ /[ \t\r\n]/) c = "\001" }
        else if (fresh && c == "#") { while (i < n && substr(text, i + 1, 1) != "\n") i++; continue }
        else if (fresh && (c == "\"" || c == "\047")) { quote = c; fresh = 0 }
        else if (c ~ /[ \t\r\n]/) { c = " "; fresh = 1 }
        else if (c == ";") { c = "\n"; fresh = 1 }
        else if (c == "{") { c = " {\n"; fresh = 1 }
        else if (fresh && c == "}") c = "\n}\n"
        else fresh = 0
        printf "%s", c
      }
      print ""
    }' "$NGINX_CONF"
}

# The same as "<block> <depth> <directive> ...". Blocks are numbered from 1; 0 is
# what is in no server block. Depth 0 is "server {" itself, 1 is directly in it.
nginx::_blocks() {
  nginx::_statements | LC_ALL=C awk '
    BEGIN { depth = 0 }
    !NF { next }
    NF == 1 && $1 == "}" { if (depth > 0) depth--; if (depth < server) server = 0; next }
    {
      opens = $NF == "{"
      if (!server && opens && NF == 2 && $1 == "server") { server = depth + 1; block++ }
      $1 = $1
      print (server ? block : 0), (server ? depth - server + 1 : depth), $0
      if (opens) depth++
    }'
}

# Chooses ClusterEye's server blocks. Prints "https <block>" and "http <block>",
# also several of each; a block with both kinds of ports can be in both:
#   - those that include our locations, else those that have such locations
#     themselves. Each kind is sought by itself
#   - no such block without TLS: a redirect, because the upgrade writes a block of
#     ours for its port: those with a name of our block with TLS, else the first.
#     Never another site
#   - no such block at all: the first with TLS and the first without
nginx::_own_blocks() {
  nginx::_blocks | LC_ALL=C awk '
    # Whether the argument of "include" is our file, also when it has wildcards.
    function ours(p,  i, c, r, e) {
      if (p ~ /^["\047]/) p = substr(p, 2, length(p) - 2)
      if (p ~ /nginx-locations\.inc$/) return 1
      if (p !~ /^\//) p = "/etc/nginx/" p
      for (i = 1; i <= length(p); i++) {
        c = substr(p, i, 1)
        if (c == "*") r = r "[^/]*"
        else if (c == "?") r = r "[^/]"
        else if (c == "[" && (e = index(substr(p, i + 2), "]"))) { c = substr(p, i, e + 2); sub(/^\[!/, "[^", c); r = r c; i += e + 1 }
        else if (c == "^" || c == "\\") return 0
        else if (c ~ /[A-Za-z0-9_\/-]/) r = r c
        else r = r "[" c "]"
      }
      r = "^" r "$"
      return "/etc/clustereye/nginx-locations.inc" ~ r || "/etc/nginx/clustereye/nginx-locations.inc" ~ r
    }
    function redirects(b) { return always[b] || (sometimes[b] && !content[b]) }
    function shares(b,  i) { for (i = 1; i <= count[b]; i++) if (name[b, i] in our_name) return 1; return 0 }
    $1 == 0 { next }
    $2 == 0 { blocks = $1; next }
    $NF == "{" { w = $3; for (i = 4; i < NF; i++) w = w " " $i; where[$2 + 1] = w; next }
    { b = $1 }
    $3 == "server_name" { for (i = 4; i <= NF; i++) if ($i != "_" && $i != "\"\"") name[b, ++count[b]] = $i }
    $3 == "listen" { if ($4 !~ /^unix:/) { kind = "http"; for (i = 5; i <= NF; i++) if ($i == "ssl") kind = "https"; on[b, kind] = 1 } }
    $3 == "include" && ours($4) { rank[b] = 2; known = 1 }
    ($3 ~ /^(grpc|proxy)_pass$/ && /(grpc|api)_backend/) || ($3 == "root" && /\/usr\/share\/clustereye\/web/) { if (!rank[b]) rank[b] = 1; known = 1 }
    ($3 == "return" && ($4 ~ /^30[12378]$/ || $4 ~ /^"?(https?:|\$scheme:)/)) || ($3 == "rewrite" && ($6 ~ /^(permanent|redirect)$/ || $5 ~ /^"?(https?:|\$scheme:)/)) {
      if ($2 == 1 || ($2 == 2 && where[2] == "location /")) always[b] = 1; else sometimes[b] = 1
    }
    ($3 ~ /^(root|alias|try_files)$/ || $3 ~ /_pass$/) && !($2 > 1 && where[2] ~ /well-known/) { content[b] = 1 }
    END {
      for (k = 1; k <= 2; k++) {
        kind = k == 1 ? "https" : "http"; best = 0; found = 0
        for (b = 1; b <= blocks; b++) if (on[b, kind] && rank[b] > best) best = rank[b]
        for (b = 1; b <= blocks; b++) if (on[b, kind] && (best ? rank[b] == best : !known && !found)) {
          found = 1; print kind, b
          if (k == 1) for (i = 1; i <= count[b]; i++) our_name[name[b, i]] = 1
        }
      }
      if (found || !known) exit
      for (b = 1; b <= blocks; b++) if (on[b, "http"] && redirects(b) && shares(b)) { found = 1; print "http", b }
      for (b = 1; b <= blocks && !found; b++) if (on[b, "http"] && redirects(b)) { found = 1; print "http", b }
    }'
}

# Prints the old includes that the nginx configuration on disk loads, with the
# sites of others. Fails when that cannot be told.
nginx::_legacy_in_use() {
  local conf file real name used=""
  conf=$(nginx::_run -T 2>/dev/null) || return 1
  # nginx names each file that it reads, also those of a wildcard.
  while IFS= read -r file; do
    real=$(realpath -m -- "$file")
    for name in nginx-locations.inc nginx-security-headers.inc; do
      [[ "$real" != "$(realpath -m -- /etc/clustereye)/$name" && "$file" != "/etc/clustereye/$name" ]] \
        || used+="${used:+ and }/etc/clustereye/$name"
    done
  done < <(sed -n 's/^# configuration file \(.*\):$/\1/p' <<< "$conf" | sort -u)
  printf '%s' "$used"
}

# Prints a line per listen directive of the installed clustereye.conf:
#   <number of the server block> <https|http> <address> <port> <name> <value>
# Without an address: "*". Unix sockets are left out. <name> is one that the block
# answers to: its first server_name that is no regular expression, with "ce" for
# a "*" at the beginning; "-" without one.
nginx::listens() {
  nginx::_blocks | LC_ALL=C awk '
    function flush(  i) { for (i = 1; i <= n; i++) print block, where[i], name, value[i]; n = 0; name = "-" }
    function usable(s) { if (s ~ /^".*"$/) s = substr(s, 2, length(s) - 2); sub(/^\*\./, "ce.", s); sub(/^\./, "", s); return s ~ /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/ ? s : "-" }
    BEGIN { name = "-" }
    $1 == 0 { next }
    $2 == 0 { flush(); block = $1 }
    $3 == "server_name" { for (i = 4; i <= NF && name == "-"; i++) name = usable($i) }
    $3 == "listen" && NF > 3 && $4 !~ /^unix:/ {
      addr = $4; port = 80; scheme = "http"
      if (addr ~ /^[0-9]+$/) { port = addr; addr = "*" }
      else if (match(addr, /:[0-9]+$/)) { port = substr(addr, RSTART + 1); addr = substr(addr, 1, RSTART - 1) }
      for (i = 5; i <= NF; i++) if ($i == "ssl") scheme = "https"
      n++; where[n] = scheme " " addr " " port
      value[n] = $4; for (i = 5; i <= NF; i++) value[n] = value[n] " " $i
    }
    END { flush() }'
}

# The same, of ClusterEye's blocks only. An address and port that several of them
# have is printed once, with the most parameters.
nginx::own_listens() {
  { nginx::_own_blocks; echo; nginx::listens; } | LC_ALL=C awk '
    !NF { second = 1; next }
    !second { own[$1, $2] = 1; next }
    !(($2, $1) in own) { next }
    { key = $2 " " ($3 == "0.0.0.0" ? "*" : $3) " " $4
      if (!(key in at)) at[key] = ++n
      if (NF > fields[key]) { fields[key] = NF; line[at[key]] = $0 } }
    END { for (i = 1; i <= n; i++) print line[i] }'
}

# Sets CE_PORT and CE_HTTP_PORT ("none") from the installed configuration,
# CE_V6_HTTPS / CE_V6_HTTP to 1 or 0 for a [::] listener or none, and
# CE_LISTEN_HTTPS / CE_LISTEN_HTTP when an administrator changed the listen
# directives to more than another port: _compose_conf then keeps them.
nginx::detect_listen() {
  local block scheme addr port name value
  CE_PORT="" CE_HTTP_PORT="" CE_LISTEN_HTTPS="" CE_LISTEN_HTTP="" CE_V6_HTTPS=0 CE_V6_HTTP=0
  local https=() http=() plain='^(\*:|0\.0\.0\.0:|\[::\]:)?([0-9]+)( ssl| http2)*$' custom_https=0 custom_http=0 v4_https=0 v4_http=0
  while read -r block scheme addr port name value; do
    if [[ $scheme == https ]]; then
      : "${CE_PORT:=$port}"
      [[ "$value" =~ $plain && "$port" == "$CE_PORT" ]] || custom_https=1
      if [[ "$addr" == "[::]" ]]; then CE_V6_HTTPS=1; else v4_https=1; fi
      https+=("$(nginx::_listen_base "$value")")
    else
      : "${CE_HTTP_PORT:=$port}"
      [[ "$value" =~ $plain && "$port" == "$CE_HTTP_PORT" ]] || custom_http=1
      if [[ "$addr" == "[::]" ]]; then CE_V6_HTTP=1; else v4_http=1; fi
      http+=("$(nginx::_listen_base "$value")")
    fi
  done < <(nginx::own_listens)
  if [[ -z "$CE_PORT" && -f "$NGINX_CONF" ]]; then
    die "No HTTPS port was found for ClusterEye in $NGINX_CONF. Put a line like this into its server block, the one that includes nginx-locations.inc: listen 443 ssl http2;"
  fi
  # The upgrade writes the whole file, so the other sites' ports go with them.
  while read -r port; do
    log::warn "Port $port is not kept: it belongs to a server block in $NGINX_CONF that is not ClusterEye's own"
  done < <({ nginx::own_listens; echo; nginx::listens; } | awk '!NF { second = 1; next } !second { own[$4]; next } !($4 in own) && !told[$4]++ { print $4 }')
  CE_PORT="${CE_PORT:-443}" CE_HTTP_PORT="${CE_HTTP_PORT:-none}"
  # The templates always listen on IPv4, which must not be added either.
  if [[ $v4_https == 0 ]]; then custom_https=1; fi
  if [[ $v4_http == 0 ]]; then custom_http=1; fi
  if [[ $custom_https == 1 && ${#https[@]} -gt 0 ]]; then CE_LISTEN_HTTPS=$(printf '%s\n' "${https[@]}"); fi
  if [[ $custom_http == 1 && ${#http[@]} -gt 0 ]]; then CE_LISTEN_HTTP=$(printf '%s\n' "${http[@]}"); fi
}

# Prints the directives that apply to ClusterEye's site with TLS: those directly in
# its block, after those outside of any server block that it does not replace.
nginx::own_tls_directives() {
  local kind own=""
  while read -r kind block; do if [[ $kind == https && -z "$own" ]]; then own=$block; fi; done < <(nginx::_own_blocks)
  [[ -n "$own" ]] || return 0
  nginx::_blocks | LC_ALL=C awk -v own="$own" '
    ($1 == 0 && $2 == 0) || ($1 == own && $2 == 1) {
      inside = $1 == own; directive = $3
      if (inside) replaced[directive] = 1
      sub(/^[0-9]+ [0-9]+ /, ""); gsub(/\001/, " ")
      n++; line[n] = $0; what[n] = directive; from[n] = inside
    }
    END { for (i = 1; i <= n; i++) if (from[i] || !(what[i] in replaced)) print line[i] }'
}

# Sets CE_NAMES_HTTPS and CE_NAMES_HTTP to the server names of ClusterEye's
# blocks, as written there, for _compose_conf. Warns about each other name.
nginx::detect_names() {
  local kind name https="" http=""
  CE_NAMES_HTTPS="_" CE_NAMES_HTTP="_"
  while read -r kind name; do
    case "$kind" in
      https) https+="${https:+ }$name" ;;
      http) http+="${http:+ }$name" ;;
      other) log::warn "The server name $(plain_text <<< "$name") is not kept: it belongs to a server block in $NGINX_CONF that is not ClusterEye's own" ;;
    esac
  done < <({ nginx::_own_blocks; echo; nginx::_blocks; } | LC_ALL=C awk '
    function show(s) { gsub(/\001/, " ", s); return s }
    function add(kind,  b, i, names, usable) {
      for (b = 1; b <= blocks; b++) if ((kind, b) in own) for (i = 1; i <= count[b]; i++) if (!((kind, name[b, i]) in kept)) {
        kept[kind, name[b, i]] = 1; names = 1; print kind, show(name[b, i])
        if (name[b, i] == "_" || name[b, i] ~ /^"?(\*\.|\.)?[A-Za-z0-9_][A-Za-z0-9_.-]*"?$/) usable = 1
      }
      # Without it the check could not ask for the site.
      if (names && !usable) print kind, "_"
    }
    function lost(b, kind,  i, s) {
      for (i = 1; i <= count[b]; i++) {
        s = name[b, i]
        if (s != "_" && s != "\"\"" && !((kind, s) in kept) && !told[s]++) print "other", show(s)
      }
    }
    !NF { second = 1; next }
    !second { own[$1, $2] = 1; next }
    $1 == 0 { next }
    { blocks = $1 }
    $3 == "server_name" { for (i = 4; i <= NF; i++) name[$1, ++count[$1]] = $i }
    $3 == "listen" && $4 !~ /^unix:/ { kind = "http"; for (i = 5; i <= NF; i++) if ($i == "ssl") kind = "https"; on[$1, kind] = 1 }
    END {
      add("https"); add("http")
      for (b = 1; b <= blocks; b++) {
        if (on[b, "https"]) lost(b, "https")
        if (on[b, "http"]) lost(b, "http")
        if (!on[b, "https"] && !on[b, "http"]) lost(b, "")
      }
    }')
  CE_NAMES_HTTPS="${https:-_}" CE_NAMES_HTTP="${http:-_}"
}

# The value without "ssl" and "http2", which the templates add.
nginx::_listen_base() {
  local word out=""
  for word in $1; do
    case "$word" in ssl|http2) ;; *) out+="${out:+ }$word" ;; esac
  done
  printf '%s\n' "$out"
}

# Dies when nginx could not take a new configuration: it does not run, or does
# not even accept the present one. Call it before anything is changed.
nginx::check_running() {
  if ! nginx::_run -t 2>/dev/null; then
    nginx::_show_test
    die "nginx does not accept its present configuration. Fix it first; check with: nginx -t"
  fi
  systemctl is-active --quiet nginx || die "nginx is not running. Start it first: systemctl start nginx"
}

nginx::_install_package() {
  if command -v nginx &>/dev/null; then
    log::info "nginx already installed"
    return 0
  fi

  log::info "Installing nginx..."
  case "$CE_OS_FAMILY" in
    debian)
      apt::install nginx
      ;;
    rhel)
      nginx::_choose_stream
      dnf install -y -q nginx
      ;;
  esac

  # Mark that we installed nginx (for uninstall)
  touch "$NGINX_MARKER"
  log::info "nginx installed"
}

# RHEL 8 has nginx in several versions (module streams) and installs the oldest,
# 1.14, unless told otherwise. Our configuration needs 1.15.3. If an administrator
# enabled a stream, or disabled the module to use other packages, that stays.
nginx::_choose_stream() {
  local streams newest
  streams=$(dnf -q module list nginx 2>/dev/null | awk '$1 == "nginx" { print $2, $3 }' || true)
  [[ $'\n'"$streams" == *$'\n1.14 [d]'* && "$streams" != *"[e]"* && "$streams" != *"[x]"* ]] || return 0
  newest=$(cut -d' ' -f1 <<< "$streams" | sort -V | tail -n 1)
  log::info "Choosing nginx ${newest} instead of 1.14, which is too old"
  dnf -qy module enable "nginx:${newest}" || die "Could not enable the module stream nginx:${newest}"
}

# ── SELinux (RHEL family) ───────────────────────────────────
# By default nginx may not connect to the API. Two booleans allow it, and both
# setsebool and they are there on a minimal RHEL 8 and 9:
#   httpd_can_network_connect  every port: databases, SSH, mail, ...
#   httpd_can_network_relay    proxy targets only: the types of HTTP, HTTP cache
#                              (8080), FTP, gopher, memcached and squid ports, and
#                              the ephemeral ones, 32768 to 60999 (50051)
# The second is the narrower one that is enough. A port label for 50051 would need
# semanage, which a minimal server does not have, and this boolean as well.
readonly NGINX_SEBOOL="httpd_can_network_relay"

nginx::_selinux_on() {
  case "$(getenforce 2>/dev/null || true)" in Enforcing|Permissive) return 0 ;; esac
  return 1
}

# False when SELinux is off, or lets nginx connect to the API. In permissive mode
# it only logs what it would forbid.
nginx::selinux_blocks() {
  local name
  nginx::_selinux_on || return 1
  for name in "$NGINX_SEBOOL" httpd_can_network_connect; do
    if [[ "$(getsebool "$name" 2>/dev/null || true)" == *"--> on" ]]; then return 1; fi
  done
}

# Lets nginx connect to the API. A boolean that an administrator set is left
# alone. So is a policy of their own that does it with both off, but that only
# shows while ClusterEye runs; otherwise our boolean is set in addition.
nginx::_allow_api() {
  local out
  nginx::selinux_blocks || { nginx::_warn_temporary; return 0; }
  if [[ "$(getenforce)" == Enforcing && -f "$NGINX_CONF" ]] && verify::proxied; then return 0; fi
  log::info "SELinux: allowing nginx to connect to the API. This can take a minute"
  if out=$(setsebool -P "$NGINX_SEBOOL" 1 2>&1); then
    log::ok "SELinux setting changed for all web servers on this host: setsebool -P $NGINX_SEBOOL 1"
  else
    [[ -z "$out" ]] || log::warn "$(plain_text <<< "$out")"
    log::warn "SELinux keeps nginx from connecting to the API, and that could not be changed. Run this yourself: setsebool -P $NGINX_SEBOOL 1"
  fi
}

# A boolean set without -P is off again after a reboot. The permanent ones are in
# this file, which only exists once there is one; getsebool does not tell.
nginx::_warn_temporary() {
  local dir found=0
  nginx::_selinux_on || return 0
  for dir in /var/lib/selinux/*/active; do
    [[ -d "$dir" ]] || continue
    found=1
    if grep -qsE "^(${NGINX_SEBOOL}|httpd_can_network_connect)=1" "$dir/booleans.local"; then return 0; fi
  done
  [[ $found == 1 ]] || return 0
  log::warn "SELinux lets nginx connect to the API now, but probably not after a reboot. To make it permanent: setsebool -P $NGINX_SEBOOL 1"
}

# On a first installation our folder is older than nginx's own, and so has the
# label of /etc. Needs no change on servers where nginx was there before.
nginx::_restore_labels() {
  nginx::_selinux_on && command -v restorecon >/dev/null || return 0
  restorecon /etc/nginx && restorecon -R "$NGINX_INC_DIR" \
    || log::warn "Could not set the SELinux labels of $NGINX_INC_DIR"
}

nginx::_render_locations() {
  local src="${CE_SCRIPT_DIR}/templates/nginx-locations.inc"
  install -d -m 0755 -o root -g root "$NGINX_INC_DIR"
  install -m 0644 -o root -g root "$src" "$NGINX_LOCATIONS_INC"
  log::info "nginx locations: $NGINX_LOCATIONS_INC"
}

# HSTS makes a browser rewrite http://host[:p] to https://host[:p], keeping an
# explicit port and mapping the default one (80) to 443. So it is safe when
# there is no plaintext port, or when the plaintext port is 80 and TLS is on
# 443 (http://host → https://host). Any other plaintext port would be sent to
# https on that same port, which has no TLS listener — see templates/nginx.conf.
nginx::_export_hsts_header() {
  local http="${CE_HTTP_PORT:-80}" https="${CE_PORT:-443}"
  if [[ "$http" == "none" || "$http" == "0" || ( "$http" == "80" && "$https" == "443" ) ]]; then
    export CE_HSTS_HEADER='add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;'
  else
    export CE_HSTS_HEADER='# HSTS disabled (--http-port enabled)'
  fi
}

nginx::_render_security_headers() {
  local src="${CE_SCRIPT_DIR}/templates/nginx-security-headers.inc"
  install -d -m 0755 -o root -g root "$NGINX_INC_DIR"
  nginx::_export_hsts_header
  local tmp
  tmp=$(mktemp)
  envsubst '$CE_HSTS_HEADER' < "$src" > "$tmp"
  install -m 0644 -o root -g root "$tmp" "$NGINX_SECURITY_HEADERS_INC"
  rm -f "$tmp"
  log::info "nginx security headers: $NGINX_SECURITY_HEADERS_INC"
}

# Chooses a new CE_NGINX_ID and sets NGINX_SUM to the SHA-256 of the file that
# nginx::refresh will write. Needs detect_listen and tls::migrate.
nginx::prepare() {
  local tmp
  CE_NGINX_ID=$(rand_hex 16)
  export CE_NGINX_ID CE_NGINX_TLS_CERT CE_NGINX_TLS_KEY CE_NGINX_TLS_MORE
  tmp=$(mktemp -d) || die "Could not create a temporary folder"
  nginx::_compose_conf "$tmp/conf" "${CE_SCRIPT_DIR}/templates/nginx.conf" "${CE_SCRIPT_DIR}/templates/nginx-http-block.conf" > /dev/null
  NGINX_SUM=$(nginx::sum "$tmp/conf")
  rm -rf "$tmp"
}

nginx::sum() { sha256sum < "$1" | cut -d' ' -f1; }

nginx::_installed_id() {
  [[ -f "$NGINX_CONF" ]] || return 0
  sed -nE 's/^ *location = \/nginx-config-id \{.* return 200 "([0-9a-f]{32})"; \}$/\1/p' "$NGINX_CONF" | head -n 1
}

nginx::_render_conf() {
  local main_tmpl="${CE_SCRIPT_DIR}/templates/nginx.conf"
  local http_tmpl="${CE_SCRIPT_DIR}/templates/nginx-http-block.conf"

  export CE_PORT="${CE_PORT:-443}"
  export CE_HTTP_PORT="${CE_HTTP_PORT:-80}"

  # Set by tls.sh; otherwise the installed paths stay.
  if [[ -z "${CE_NGINX_TLS_CERT:-}" ]]; then
    local certs keys pass
    tls::_configured
    tls::_use
  fi
  export CE_NGINX_TLS_CERT CE_NGINX_TLS_KEY CE_NGINX_TLS_MORE

  # An installation over itself keeps the id, so that the file stays the same.
  if [[ -z "${CE_NGINX_ID:-}" ]]; then CE_NGINX_ID=$(nginx::_installed_id); fi
  export CE_NGINX_ID="${CE_NGINX_ID:-$(rand_hex 16)}"

  NGINX_BACKUP=""
  # Render the new config to a temp path first so we can compare against
  # whatever is currently on disk.
  local new_dir new_conf
  new_dir=$(mktemp -d) || die "Could not create a temporary folder"
  new_conf="$new_dir/conf"
  nginx::_compose_conf "$new_conf" "$main_tmpl" "$http_tmpl"

  if [[ -f "$NGINX_CONF" ]] && cmp -s "$new_conf" "$NGINX_CONF"; then
    log::info "nginx config already up-to-date: $NGINX_CONF"
    rm -rf "$new_dir"
    return 0
  fi

  if [[ -f "$NGINX_CONF" ]]; then
    local bak="${NGINX_CONF}.bak.$(date +%s)"
    cp -p "$NGINX_CONF" "$bak" && sync -- "$bak" "${NGINX_CONF%/*}" || die "Could not keep a copy of $NGINX_CONF"
    NGINX_BACKUP="$bak"
    log::info "Backed up previous nginx config to $bak"
  fi

  install -m 0644 -o root -g root "$new_conf" "$NGINX_CONF"
  # Not left to the system: a change of the database can follow for an hour.
  sync -- "$NGINX_CONF" "${NGINX_CONF%/*}" || die "Could not store $NGINX_CONF"
  rm -rf "$new_dir"
  log::info "nginx config written: $NGINX_CONF (HTTPS=${CE_PORT}, HTTP=${CE_HTTP_PORT})"
}

# True when the host can actually bind an IPv6 socket. Covers both
# ipv6.disable=1 (no /proc/net/if_inet6) and the disable_ipv6 sysctl
# (file exists but [::] binds fail with EADDRNOTAVAIL).
nginx::_ipv6_available() {
  [[ -e /proc/net/if_inet6 ]] || return 1
  local v
  v=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 0)
  [[ "$v" == "0" ]]
}

# <dest> must be in a folder that only root can write to: it uses a second file there.
nginx::_compose_conf() {
  local dest="$1" main_tmpl="$2" http_tmpl="$3" https="$CE_PORT" http="$CE_HTTP_PORT"

  if nginx::_ipv6_available; then
    export CE_LISTEN_V6_SSL="listen [::]:${CE_PORT} ssl http2;"
    export CE_LISTEN_V6_HTTP="listen [::]:${CE_HTTP_PORT} http2;"
  else
    log::info "IPv6 not available on this host — skipping [::] listeners"
    export CE_LISTEN_V6_SSL="# IPv6 disabled on host — no [::] listener"
    export CE_LISTEN_V6_HTTP="# IPv6 disabled on host — no [::] listener"
  fi
  if [[ "${CE_V6_HTTPS:-1}" == 0 ]]; then CE_LISTEN_V6_SSL="# no [::] listener, as before"; fi
  if [[ "${CE_V6_HTTP:-1}" == 0 ]]; then CE_LISTEN_V6_HTTP="# no [::] listener, as before"; fi
  # See nginx::detect_listen: the first line goes into the template's own.
  if [[ -n "${CE_LISTEN_HTTPS:-}" ]]; then
    https="${CE_LISTEN_HTTPS%%$'\n'*}"
    CE_LISTEN_V6_SSL=$(nginx::_more_listens "$CE_LISTEN_HTTPS" "ssl http2")
  fi
  if [[ -n "${CE_LISTEN_HTTP:-}" ]]; then
    http="${CE_LISTEN_HTTP%%$'\n'*}"
    CE_LISTEN_V6_HTTP=$(nginx::_more_listens "$CE_LISTEN_HTTP" http2)
  fi

  CE_PORT="$https" CE_SERVER_NAME="${CE_NAMES_HTTPS:-_}" envsubst '$CE_PORT $CE_SERVER_NAME $CE_LISTEN_V6_SSL $CE_NGINX_TLS_CERT $CE_NGINX_TLS_KEY $CE_NGINX_TLS_MORE $CE_NGINX_ID' < "$main_tmpl" > "${dest}.tmp"

  if [[ "${CE_HTTP_PORT}" != "none" && "${CE_HTTP_PORT}" != "0" ]]; then
    printf "\n" >> "${dest}.tmp"
    CE_HTTP_PORT="$http" CE_SERVER_NAME="${CE_NAMES_HTTP:-_}" envsubst '$CE_HTTP_PORT $CE_SERVER_NAME $CE_LISTEN_V6_HTTP' < "$http_tmpl" >> "${dest}.tmp"
  fi

  mv -f "${dest}.tmp" "$dest"
}

nginx::_more_listens() { # <values, one per line> <parameters>
  printf '%s\n' "# listen directives kept from the configuration before"
  sed -e 1d -e "s/.*/    listen & $2;/" <<< "$1"
}

nginx::_disable_default_site() {
  # Debian/Ubuntu: remove sites-enabled/default (symlink or file).
  # Even if symlink-only, removing it stops nginx from loading the default
  # site, but if anything later re-creates the symlink (e.g. apt reinstall)
  # the underlying sites-available/default would be active again — so we
  # disable the source file too.
  if [[ -e /etc/nginx/sites-enabled/default ]]; then
    rm -f /etc/nginx/sites-enabled/default
    log::info "Disabled /etc/nginx/sites-enabled/default"
  fi

  if [[ -f /etc/nginx/sites-available/default ]]; then
    mv /etc/nginx/sites-available/default \
       /etc/nginx/sites-available/default.disabled-by-clustereye
    log::info "Disabled /etc/nginx/sites-available/default (renamed)"
  fi

  # Debian/Ubuntu: rename conf.d/default.conf if any nginx package shipped one
  if [[ -f /etc/nginx/conf.d/default.conf ]]; then
    mv /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.disabled-by-clustereye
    log::info "Disabled /etc/nginx/conf.d/default.conf (renamed to .disabled-by-clustereye)"
  fi

  # Generic safety net: scan for any non-clustereye config that listens on
  # the plaintext HTTP port we are about to use, and disable those files so
  # they don't fight our server block over the bind. Touch only the well-
  # known default-site filenames to avoid disabling user-added sites.
  local http_port="${CE_HTTP_PORT:-80}"
  if [[ "$http_port" != "none" && "$http_port" != "0" ]]; then
    local f
    for f in \
      /etc/nginx/conf.d/default.conf \
      /etc/nginx/sites-enabled/default \
      /etc/nginx/sites-available/default; do
      [[ -e "$f" ]] || continue
      if grep -qE "^\s*listen\s+(\[::\]:)?${http_port}\b" "$f" 2>/dev/null; then
        mv "$f" "${f}.disabled-by-clustereye"
        log::info "Disabled $f (was listening on port ${http_port})"
      fi
    done
  fi

  # RHEL/Oracle: comment out default server block in nginx.conf
  if [[ "$CE_OS_FAMILY" == "rhel" ]]; then
    local main_conf="/etc/nginx/nginx.conf"
    if [[ -f "$main_conf" ]] && grep -q "listen.*80.*default_server" "$main_conf" 2>/dev/null; then
      # Backup before modifying
      cp "$main_conf" "${main_conf}.bak.$(date +%s)"
      # Comment out the server block that listens on port 80
      sed -i '/^[[:space:]]*server {/,/^[[:space:]]*}/{
        /listen.*80.*default_server/s/^/#/
      }' "$main_conf"
      log::info "Commented default server block in nginx.conf (RHEL)"
    fi
  fi
}

# Runs nginx without a terminal, so that it cannot ask for a key's passphrase
# (openssl opens /dev/tty, whatever stdin is). With a time limit: the includes of
# an old server belong to clustereye, and reading a FIFO there would never end.
nginx::_run() {
  local limit=120
  if [[ "${CE_TESTING:-}" == 1 ]]; then limit="${CE_NGINX_TEST_LIMIT:-$limit}"; fi
  timeout -k 5 "$limit" setsid -w nginx "$@" < /dev/null
}

# Prints why nginx -t fails. It quotes the configuration, and an old server's
# includes belong to clustereye.
nginx::_show_test() {
  local line
  { nginx::_run -t 2>&1 || { [[ $? != 124 ]] || echo "nginx -t did not end in time"; }; } | plain_text | while IFS= read -r line; do log::err "  $line"; done
}

nginx::_validate() {
  if ! nginx::_run -t 2>/dev/null; then
    log::err "nginx configuration test failed"
    nginx::_show_test

    # Never leave the broken file there: nginx would not start again. During an
    # upgrade the restore then puts all nginx files back.
    if [[ -f "$NGINX_CONF" ]]; then
      local broken="${NGINX_CONF}.broken.$(date +%s)"
      mv "$NGINX_CONF" "$broken"
      log::warn "Moved broken config to $broken"
      if [[ -n "${NGINX_BACKUP:-}" ]]; then cp -p "$NGINX_BACKUP" "$NGINX_CONF"; fi
    fi
    die "nginx does not accept the new configuration"
  fi
  log::info "nginx configuration test passed"
}

nginx::_enable_and_reload() {
  systemctl enable nginx 2>/dev/null || true

  # Restart (not reload) — graceful reload keeps old workers bound to old
  # ports, so port changes (e.g. --http-port) cause "Address already in use".
  if systemctl is-active --quiet nginx; then
    systemctl stop nginx 2>/dev/null || true
  fi

  local i
  for i in 1 2 3 4 5; do
    if systemctl start nginx 2>/dev/null; then
      log::info "nginx started"
      return 0
    fi
    log::warn "nginx start failed (attempt $i/5) — old workers may still be releasing ports, retrying in 1s..."
    sleep 1
  done

  log::err "$(systemctl status nginx --no-pager 2>&1 | head -20)"
  die "Failed to start nginx after 5 attempts. Check: journalctl -u nginx"
}
