#!/usr/bin/env bash
# tls.sh — TLS certificate provisioning (self-signed or user-provided) and the
# move out of /etc/clustereye. Needs common.sh and nginx.sh.
#
# nginx reads the certificate and key as root, so they live where only root can
# change them. Earlier versions kept them in TLS_OLD_DIR; its parent belongs to
# the unprivileged clustereye user, who can put another directory in its place.

readonly TLS_DIR="/etc/nginx/clustereye/tls"
readonly TLS_CERT="${TLS_DIR}/server.crt"
readonly TLS_KEY="${TLS_DIR}/server.key"
readonly TLS_PASS="${TLS_DIR}/server.pass"   # ssl_password_file, only when one was used
# In TLS_DIR from tls::migrate until the upgrade has succeeded: these files are
# copies of the old folder's, not files an administrator put there.
readonly TLS_MARKER="${TLS_DIR}/.upgrade-unfinished"
readonly TLS_OLD_DIR="/etc/clustereye/tls"
readonly TLS_OLD_NOTE="/etc/clustereye/tls-MOVED.txt"

tls::setup() {
  log::step "Configuring TLS certificates"

  case "${CE_TLS:-self-signed}" in
    self-signed)
      # Installing over an existing server keeps its certificate.
      if tls::_has_certificate; then tls::migrate; else tls::_generate_self_signed; fi ;;
    provided)    tls::_install_provided ;;
    *) die "Invalid --tls value: $CE_TLS (expected: self-signed|provided)" ;;
  esac
}

# ── Move from the old folder ────────────────────────────────

# Makes sure nginx has a certificate that only root can change, and sets the
# CE_NGINX_TLS_* variables, which nginx::refresh writes:
#   paths outside the old folder      kept as they are
#   new folder filled by the admin    used as it is
#   otherwise                         the old files are copied, links kept as
#                                     links; also over the copy of a failed run
# The old folder stays: see tls::remove_legacy. Dies, with nothing changed, when
# the certificate cannot be used, so call it before the API is stopped.
# tls::undo_migrate takes the copy away again, until nginx::refresh.
tls::migrate() {
  local certs keys pass
  log::step "Checking the TLS certificate"
  tls::_configured
  [[ -z "$TLS_PROBLEM" ]] \
    || die "The certificate in $NGINX_CONF cannot be read: $TLS_PROBLEM. Put both lines directly into ClusterEye's server block in that file: \"ssl_certificate <path>;\" and \"ssl_certificate_key <path>;\". A path may not contain ; { } or a backslash"
  if ! tls::_is_old "${certs[0]}" || ! tls::_is_old "${keys[0]}"; then
    tls::_use
    tls::_check_kept
    if [[ "${certs[0]}" == "$TLS_CERT" && -e "$TLS_OLD_DIR" ]]; then
      log::warn "The files in $TLS_OLD_DIR are ignored. Renewed ones belong in $TLS_DIR"
    fi
    return 0
  fi

  if [[ ! -e "$TLS_MARKER" ]]; then
    if tls::_filled; then
      log::warn "nginx will use the certificate in $TLS_DIR; the one in $TLS_OLD_DIR is ignored. Renewed files belong in $TLS_DIR"
      certs=("$TLS_CERT") keys=("$TLS_KEY")
      if tls::_is_old "$pass" && [[ -e "$TLS_PASS" ]]; then pass="$TLS_PASS"; fi
      tls::_use
      tls::_check_pair "$TLS_CERT" "$TLS_KEY" "$pass"
      return 0
    fi
    [[ -z "$(ls -A "$TLS_DIR" 2>/dev/null)" ]] \
      || die "$TLS_DIR needs both server.crt and server.key. Add what is missing, or empty the folder to use the files in $TLS_OLD_DIR"
  fi
  if ! (tls::_copy_old "$(tls::_old_name "${certs[0]}")" "$(tls::_old_name "${keys[0]}")"); then
    rm -rf "${TLS_DIR}.new"
    exit 1
  fi
  TLS_COPIED=1
  certs=("$TLS_CERT") keys=("$TLS_KEY")
  if tls::_is_old "$pass"; then pass="$TLS_PASS"; fi
  tls::_use
  log::ok "TLS certificate moved to $TLS_DIR"
}

tls::undo_migrate() {
  if [[ "${TLS_COPIED:-0}" == 1 && -e "$TLS_MARKER" ]]; then rm -rf "$TLS_DIR"; fi
  rmdir "$NGINX_INC_DIR" 2>/dev/null || true
}

# Sets certs[], keys[] and pass of the caller to the values of ssl_certificate,
# ssl_certificate_key and ssl_password_file in the installed nginx
# configuration, exactly as written there: those of ClusterEye's server block,
# because the certificates of two sites cannot be mixed. Without a pair: the old
# folder's, or the new one's when that is filled. TLS_PROBLEM then says why there
# is no pair, or is empty.
tls::_configured() {
  local site value word='^("[^"\\;{}]*"|'\''[^'\''\\;{}]*'\''|[^"'\''\\;{}[:space:]]+)$'
  certs=() keys=() pass="" TLS_PROBLEM=""
  site=$(nginx::own_tls_directives)
  while IFS= read -r value; do certs+=("$value"); done < <(tls::_directive ssl_certificate <<< "$site")
  while IFS= read -r value; do keys+=("$value"); done < <(tls::_directive ssl_certificate_key <<< "$site")
  pass=$(tls::_directive ssl_password_file <<< "$site")
  pass="${pass%%$'\n'*}"

  if [[ -f "$NGINX_CONF" ]]; then
    if [[ ${#certs[@]} == 0 || ${#certs[@]} != "${#keys[@]}" ]]; then
      TLS_PROBLEM="it has no complete pair of certificate and key"
    fi
    for value in "${certs[@]}" "${keys[@]}" ${pass:+"$pass"}; do
      [[ "$value" =~ $word ]] || TLS_PROBLEM="a path has characters that are not supported here"
    done
  fi

  if [[ ${#certs[@]} == 0 || ${#keys[@]} == 0 ]]; then
    # A failed run can have put the configuration aside: its copy is not final.
    if tls::_filled && [[ ! ( -e "$TLS_MARKER" && -d "$TLS_OLD_DIR" ) ]]; then
      certs=("$TLS_CERT") keys=("$TLS_KEY")
    else
      certs=("${TLS_OLD_DIR}/server.crt") keys=("${TLS_OLD_DIR}/server.key")
    fi
  elif [[ ${#certs[@]} != "${#keys[@]}" ]] || { [[ ${#certs[@]} -gt 1 ]] && tls::_is_old "${certs[@]}" "${keys[@]}"; }; then
    certs=("${certs[0]}") keys=("${keys[0]}")
  fi
  if [[ "$(nginx::_blocks | grep -cE '^[0-9]+ [0-9]+ ssl_certificate ')" -gt ${#certs[@]} ]]; then
    log::warn "$NGINX_CONF names several certificates; not all are kept, only: $(plain_text <<< "${certs[*]}")"
  fi
}

# Hands certs[], keys[] and pass of the caller to nginx::_render_conf.
tls::_use() {
  local i
  CE_NGINX_TLS_CERT="${certs[0]}" CE_NGINX_TLS_KEY="${keys[0]}" CE_NGINX_TLS_MORE=""
  for ((i = 1; i < ${#certs[@]}; i++)); do
    CE_NGINX_TLS_MORE+=$'\n'"    ssl_certificate     ${certs[i]};"$'\n'"    ssl_certificate_key ${keys[i]};"
  done
  if [[ -n "$pass" ]]; then CE_NGINX_TLS_MORE+=$'\n'"    ssl_password_file   $pass;"; fi
}

# Puts each directive and block name of an nginx configuration on its own line,
# without comments.
tls::_tokens() { sed -E 's/(^|[[:space:]])#.*//' | tr ';{}' '\n\n\n'; }

# tls::_directive <name regex>: prints the values of these directives in tokens
# on stdin, one per line.
tls::_directive() {
  sed -nE "s/^[[:space:]]*($1)[[:space:]]+(.*[^[:space:]])[[:space:]]*\$/\2/p"
}

tls::_unquote() {
  local v="$1"
  if [[ "$v" == \"*\" || "$v" == \'*\' ]]; then v="${v:1:${#v}-2}"; fi
  printf '%s\n' "$v"
}

# True when one of the values is in the old folder.
tls::_is_old() {
  local v
  for v in "$@"; do
    if [[ "$(tls::_unquote "$v")" == "$TLS_OLD_DIR"/* ]]; then return 0; fi
  done
  return 1
}

tls::_old_name() { local v; v=$(tls::_unquote "$1"); printf '%s\n' "${v#"$TLS_OLD_DIR"/}"; }

tls::_filled() { [[ ( -s "$TLS_CERT" || -L "$TLS_CERT" ) && ( -s "$TLS_KEY" || -L "$TLS_KEY" ) ]]; }

tls::_has_certificate() {
  local certs keys pass
  tls::_filled && return 0
  tls::_configured
  [[ -f "$(tls::_unquote "${certs[0]}")" && -f "$(tls::_unquote "${keys[0]}")" ]]
}

# The administrator chose these paths, so a weak place is only a warning. Uses
# certs[], keys[] and pass of the caller.
tls::_check_kept() {
  local path cert key i
  log::info "nginx keeps its certificate: $(plain_text <<< "${certs[*]}")"
  for path in "${certs[@]}" "${keys[@]}" "$pass"; do
    path=$(tls::_unquote "$path")
    [[ "$path" == /* && "$path" != *'$'* ]] || continue
    [[ -e "$path" ]] || die "$NGINX_CONF names a file that does not exist: $(plain_text <<< "$path")"
    path::root_only "$path" \
      || log::warn "Users other than root can replace $(plain_text <<< "$path: ${PATH_ERR:-${PATH_BAD[*]} does not belong to root alone}")"
  done
  for i in "${!certs[@]}"; do
    cert=$(tls::_unquote "${certs[i]}") key=$(tls::_unquote "${keys[i]}")
    if [[ -f "$cert" && -f "$key" ]]; then tls::_check_pair "$cert" "$key" "$pass"; fi
  done
}

# tls::_copy_old <cert> <key>: builds TLS_DIR from two files, named relative to
# the old folder, and from the password file if pass of the caller is there too.
# Run it in a subshell: it changes the directory.
#
# clustereye can exchange the old folder at any moment. So it is entered once,
# and checked after that: from then on "." is that very directory, wherever its
# name points to, and only root can change what is in it.
tls::_copy_old() {
  local new="${TLS_DIR}.new" discard="${TLS_DIR}.discard" here cert_src key_src pass_src="" pass_name="" new_pass="$pass"
  here=$(tls::_old_path)
  [[ -d "$TLS_OLD_DIR" ]] || die "No TLS certificate found: $TLS_OLD_DIR does not exist"
  tls::_enter_old \
    || die "$TLS_OLD_DIR is a link or was replaced just now. If you made the link, name the real files in $NGINX_CONF instead"

  cert_src=$(tls::_source "$1") || exit 1
  key_src=$(tls::_source "$2") || exit 1
  if tls::_is_old "$pass"; then
    pass_name=$(tls::_old_name "$pass") new_pass="$new/server.pass"
    pass_src=$(tls::_source "$pass_name") || exit 1
  fi
  tls::_require_root_only . "" "$cert_src" "$1" "$key_src" "$2" ${pass_src:+"$pass_src" "$pass_name"}

  rm -rf "$new"
  install -d -m 0755 -o root -g root "$NGINX_INC_DIR" && install -d -m 0755 -o root -g root "$new" \
    || die "Could not create $new"
  tls::_place "$cert_src" "$new/server.crt" 0644
  tls::_place "$key_src" "$new/server.key" 0600
  [[ -z "$pass_src" ]] || tls::_place "$pass_src" "$new/server.pass" 0600
  (umask 077; : > "$new/${TLS_MARKER##*/}") || die "Could not write in $new"
  tls::_check_pair "$new/server.crt" "$new/server.key" "$new_pass" "$TLS_OLD_DIR/$1" "$TLS_OLD_DIR/$2"
  sync -- "$new"/* "$new" || true
  # Renames only: after a crash TLS_DIR has the whole set or does not exist, and
  # the next run starts again. nginx still reads the old folder.
  tls::_drop_discard "$new"   # of a crash here
  if [[ -e "$TLS_MARKER" ]]; then mv -T "$TLS_DIR" "$discard" || die "Could not replace $TLS_DIR"; fi
  mv -T "$new" "$TLS_DIR" || die "Could not create $TLS_DIR"
  tls::_drop_discard "$TLS_DIR"
}

# Deletes tls.discard, unless it has a file that differs from the one of the same
# name in <replacement>: an administrator can have put it there. Then it is kept
# under a name that the next run does not use.
tls::_drop_discard() { # <replacement>
  local discard="${TLS_DIR}.discard" f kept
  [[ -e "$discard" ]] || return 0
  for f in "$discard"/*; do
    [[ -e "$f" || -L "$f" ]] || continue
    if [[ -L "$f" || -L "$1/${f##*/}" ]]; then
      [[ "$(readlink -- "$f")" != "$(readlink -- "$1/${f##*/}")" ]] || continue
    elif cmp -s -- "$f" "$1/${f##*/}"; then
      continue
    fi
    kept="${discard}-$(date +%Y%m%d%H%M%S)"
    while [[ -e "$kept" ]]; do kept+="x"; done
    mv -T "$discard" "$kept" || die "Could not rename $discard"
    log::warn "The certificate files that an unfinished upgrade had put into $TLS_DIR were replaced by different ones. They are kept in $kept; delete it if you do not need them"
    return 0
  done
  rm -rf "$discard"
}

# The real path: an administrator may keep /etc/clustereye itself elsewhere.
tls::_old_path() { printf '%s\n' "$(realpath -m -- "${TLS_OLD_DIR%/*}")/${TLS_OLD_DIR##*/}"; }

# Enters the old folder. False when a link led somewhere else. Who owns it is
# still to be checked, on ".".
tls::_enter_old() {
  cd -P -- "$TLS_OLD_DIR" 2>/dev/null && [[ "$(readlink /proc/self/cwd)" == "$(tls::_old_path)" ]]
}

# Prints what <name> in the current directory (the old folder) stands for:
# "./<name>" for a file in the folder, following links inside it, or the
# absolute target of the first link that leaves it. The folder goes away, so a
# link to a file in it must not be kept. Uses here of _copy_old. The result is
# still to be judged, together with "." itself.
tls::_source() {
  local name="$1" target base hops=0
  while [[ -L "./$name" ]]; do
    # A folder in here that others can change: name it instead of the link's target.
    if [[ "$name" == */* ]] && ! path::root_only "./${name%/*}"; then name="${name%/*}"; break; fi
    (( ++hops <= 10 )) || die "Too many links: $(tls::_shown "./$1")"
    target=$(readlink -- "./$name") || die "Could not read the link $(tls::_shown "./$name")"
    if [[ "$target" != /* ]]; then
      base="$here"
      if [[ "$name" == */* ]]; then base+="/${name%/*}"; fi
      while [[ "$target" == ../* || "$target" == ./* ]]; do
        if [[ "$target" == ../* ]]; then base="${base%/*}"; fi
        target="${target#*/}"
      done
      target="$base/$target"
    fi
    case "$target" in
      */../*) printf '%s\n' "$target"; return 0 ;;
      "$here"/*)        name="${target#"$here"/}" ;;
      "$TLS_OLD_DIR"/*) name="${target#"$TLS_OLD_DIR"/}" ;;
      *) printf '%s\n' "$target"; return 0 ;;
    esac
  done
  printf '%s\n' "./$name"
}

# tls::_require_root_only [<source> <name>]...: dies, with the commands that fix
# it, unless root alone controls every source. Uses the *_src of _copy_old.
tls::_require_root_only() {
  local src name p q chmod_list="" movable=1 copy
  while [[ $# -gt 0 ]]; do
    src="$1" name="$2"; shift 2
    if ! path::root_only "$src"; then
      [[ -z "$PATH_ERR" ]] || die "Cannot use $(tls::_shown "./$name"): $(tls::_shown "$PATH_ERR")"
      for p in "${PATH_BAD[@]}"; do
        log::err "$(tls::_shown "$p") does not belong to root alone, so other users could replace the certificate or key"
        # Closing /tmp or taking /etc/clustereye away would break other things.
        if [[ -k "$p" || "$p" == "${TLS_OLD_DIR%/*}" ]]; then movable=0; fi
        printf -v q '%q' "$(tls::_full "$p")"
        [[ " $chmod_list " == *" $q "* ]] || chmod_list+="${chmod_list:+ }$q"
      done
    elif [[ "$src" != . && ! -f "$src" ]]; then
      die "Not a regular file: $(tls::_shown "$src")"
    fi
  done
  [[ -n "$chmod_list" ]] || return 0

  # The copies count as the administrator's: no marker.
  printf -v copy 'install -d -m 0755 %q && install -m 0600 %q %q && install -m 0600 %q %q' \
    "$TLS_DIR" "$(tls::_full "$cert_src")" "$TLS_CERT" "$(tls::_full "$key_src")" "$TLS_KEY"
  if [[ -n "$pass_src" ]]; then
    printf -v q ' && install -m 0600 %q %q' "$(tls::_full "$pass_src")" "$TLS_PASS"
    copy+="$q"
  fi
  if [[ -e "$TLS_MARKER" ]]; then copy="rm -f $TLS_MARKER && $copy"; fi
  log::err "First make sure that these are still your files. Then run:"
  if [[ $movable == 1 ]]; then
    log::err "  $(plain_text <<< "chown root:root $chmod_list && chmod go-w $chmod_list")"
    log::err "Or keep copies that you renew yourself:"
  fi
  log::err "  $(plain_text <<< "$copy")"
  die "Nothing was changed. Start again after that."
}

# The full path of a source: below "." is in the old folder.
tls::_full() {
  case "$1" in
    .)   printf '%s\n' "$TLS_OLD_DIR" ;;
    ./*) printf '%s\n' "$TLS_OLD_DIR/${1#./}" ;;
    *)   printf '%s\n' "$1" ;;
  esac
}
tls::_shown() { tls::_full "$1" | plain_text; }  # for a message

# New files, not moved ones, so that they get the SELinux label of /etc/nginx.
tls::_place() { # <source> <dest> <mode>
  if [[ "$1" == /* ]]; then
    ln -s -- "$1" "$2" || die "Could not create $2"
  else
    (umask 077; cat -- "$1" > "$2") && chmod "$3" "$2" || die "Could not write $2"
  fi
}

# tls::_check_pair <cert> <key> <ssl_password_file value or ""> [<shown cert>
# <shown key>]: dies unless they belong together. Never asks for a passphrase
# and never prints key material.
tls::_check_pair() {
  local key="$2" pass_file cert_pub key_pub from=pass:
  local shown_cert shown_key
  shown_cert=$(plain_text <<< "${4:-$1}") shown_key=$(plain_text <<< "${5:-$2}")
  cert_pub=$(openssl x509 -in "$1" -noout -pubkey < /dev/null 2>/dev/null) \
    || die "Not a readable certificate: $shown_cert"
  if grep -q ENCRYPTED -- "$key"; then
    if [[ -z "$3" ]]; then
      log::warn "The key is protected by a passphrase, so it was not compared with the certificate: $shown_key"
      log::warn "$NGINX_CONF has no ssl_password_file for it; nginx needs one in another file"
      return 0
    fi
    pass_file=$(tls::_unquote "$3")
    if [[ "$pass_file" == /* && -f "$pass_file" ]]; then from="file:$pass_file"; fi
  fi
  if ! key_pub=$(openssl pkey -in "$key" -passin "$from" -pubout < /dev/null 2>/dev/null); then
    # openssl reads only the first line of the file; nginx tries all of them.
    if [[ -n "$3" ]] && grep -q ENCRYPTED -- "$key"; then return 0; fi
    die "Not a readable private key: $shown_key"
  fi
  [[ "$cert_pub" == "$key_pub" ]] \
    || die "The certificate and the key do not belong together: $shown_cert, $shown_key"
}

# Removes the old folder and leaves a note, so that a script that still copies
# renewed files there fails instead of doing nothing. Call it only when an
# upgrade has succeeded: restoring the previous version needs the folder.
tls::remove_legacy() {
  local aside used=0
  rm -f "$TLS_MARKER"
  [[ -e "$TLS_OLD_DIR" || -L "$TLS_OLD_DIR" ]] || return 0
  tls::_old_in_use || used=$?
  if [[ $used == 0 ]]; then
    log::warn "nginx still uses files in $TLS_OLD_DIR, which user clustereye could replace. Move them, for example to $TLS_DIR"
    return 0
  elif [[ $used == 2 ]]; then
    log::warn "$TLS_OLD_DIR stays: \"nginx -T\" fails, so it is not known whether nginx still uses it"
    return 0
  fi
  if ! (tls::_delete_copies); then
    aside="${TLS_OLD_DIR}.old-$(date +%Y%m%d%H%M%S)"
    if ! run_as --timeout 10 clustereye mv -T -- "$TLS_OLD_DIR" "$aside"; then
      log::warn "Could not remove $TLS_OLD_DIR; nginx does not use it any more"
      return 0
    fi
    log::warn "nginx does not use $TLS_OLD_DIR any more. It had other files than $TLS_DIR, kept in $aside"
  fi
  write_as_clustereye "$TLS_OLD_NOTE" 0644 <<EOF || log::warn "Could not write $TLS_OLD_NOTE"
The TLS certificate of ClusterEye is no longer kept in $TLS_OLD_DIR.
nginx reads:
  ${CE_NGINX_TLS_CERT:-$TLS_CERT}
  ${CE_NGINX_TLS_KEY:-$TLS_KEY}
Put renewed files there, then run: nginx -t && systemctl reload nginx
EOF
}

# Returns 0 when the nginx configuration, with the sites of others, needs the old
# folder, 1 when not, and 2 when that cannot be told.
tls::_old_in_use() {
  local conf old value
  conf=$(nginx::_run -T 2>/dev/null | tls::_tokens) || return 2
  [[ "$conf" != *"$TLS_OLD_DIR/"* ]] || return 0
  old=$(tls::_old_path)
  while IFS= read -r value; do
    value=$(tls::_unquote "$value")
    [[ "$value" == /* ]] || value="/etc/nginx/$value"
    # A link elsewhere that leads into the folder.
    [[ "$(realpath -m -- "$value")" != "$old"/* ]] || return 0
  done < <(tls::_directive '[a-z_]*ssl_[a-z_]*|auth_basic_user_file|include' <<< "$conf")
  return 1
}

# Deletes the old folder, unless it has something that is in neither of the
# files nginx uses in TLS_DIR. Links count as copies. Run it in a subshell.
tls::_delete_copies() {
  local f
  tls::_enter_old && path::root_only . || return 1
  shopt -s dotglob nullglob
  for f in ./*; do
    [[ -L "$f" ]] && continue
    [[ -f "$f" ]] && { cmp -s -- "$f" "$TLS_CERT" || cmp -s -- "$f" "$TLS_KEY" || cmp -s -- "$f" "$TLS_PASS"; } || return 1
  done
  for f in ./*; do rm -f -- "$f" || return 1; done
  cd / && rmdir -- "$TLS_OLD_DIR" 2>/dev/null
}

# ── New certificates ────────────────────────────────────────

tls::_generate_self_signed() {
  local certs=("$TLS_CERT") keys=("$TLS_KEY") pass=""
  tls::_use

  log::info "Generating 10-year self-signed ECDSA certificate..."

  # Build SANs list
  local sans="DNS:localhost,IP:127.0.0.1,IP:::1"

  # Add --domain to SANs
  if [[ -n "${CE_DOMAIN:-}" ]]; then
    if [[ "$CE_DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      sans="${sans},IP:${CE_DOMAIN}"
    else
      sans="${sans},DNS:${CE_DOMAIN}"
    fi
  fi

  # Add --bind-host to SANs
  local bind_host="${CE_BIND_HOST:-0.0.0.0}"
  if [[ "$bind_host" != "0.0.0.0" && "$bind_host" != "::" && "$bind_host" != "${CE_DOMAIN:-}" ]]; then
    if [[ "$bind_host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      sans="${sans},IP:${bind_host}"
    else
      sans="${sans},DNS:${bind_host}"
    fi
  fi

  if [[ -n "${CE_EXTRA_HOSTNAMES:-}" ]]; then
    IFS=',' read -ra hostnames <<< "$CE_EXTRA_HOSTNAMES"
    for h in "${hostnames[@]}"; do
      h=$(echo "$h" | xargs)  # trim whitespace
      if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        sans="${sans},IP:${h}"
      else
        sans="${sans},DNS:${h}"
      fi
    done
  fi

  # Create OpenSSL config (multi-distro compatible, no -addext)
  local cnf
  cnf=$(mktemp)
  cat > "$cnf" <<EOF
[req]
default_bits       = 256
prompt             = no
distinguished_name = dn
x509_extensions    = v3_ext

[dn]
CN = ClusterEye

[v3_ext]
subjectAltName = ${sans}
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
EOF

  # Generate ECDSA key + self-signed cert
  openssl ecparam -name prime256v1 -genkey -noout -out "${TLS_KEY}.tmp" 2>/dev/null
  openssl req -new -x509 -key "${TLS_KEY}.tmp" -out "${TLS_CERT}.tmp" \
    -days 3650 -config "$cnf" -extensions v3_ext 2>/dev/null

  # Atomic rename
  mv -f "${TLS_KEY}.tmp" "$TLS_KEY"
  mv -f "${TLS_CERT}.tmp" "$TLS_CERT"
  rm -f "$cnf"

  # Permissions
  chmod 0600 "$TLS_KEY"
  chmod 0644 "$TLS_CERT"
  chown root:root "$TLS_KEY" "$TLS_CERT"

  log::ok "Self-signed TLS certificate generated (valid 10 years)"
  log::info "  Cert: $TLS_CERT"
  log::info "  Key:  $TLS_KEY"
  log::info "  SANs: $sans"
}

tls::_install_provided() {
  local cert_src="${CE_TLS_CERT:-}"
  local key_src="${CE_TLS_KEY:-}"

  [[ -n "$cert_src" ]] || die "--cert is required when --tls=provided"
  [[ -n "$key_src" ]]  || die "--key is required when --tls=provided"
  [[ -f "$cert_src" ]] || die "Certificate file not found: $cert_src"
  [[ -f "$key_src" ]]  || die "Key file not found: $key_src"

  local certs keys pass
  # A passphrase stays where an earlier install has it.
  tls::_configured
  grep -q ENCRYPTED -- "$key_src" || pass=""
  tls::_check_pair "$cert_src" "$key_src" "$pass"

  install -m 0644 -o root -g root "$cert_src" "$TLS_CERT"
  install -m 0600 -o root -g root "$key_src" "$TLS_KEY"
  certs=("$TLS_CERT") keys=("$TLS_KEY")
  tls::_use

  log::ok "User-provided TLS certificates installed"
}
