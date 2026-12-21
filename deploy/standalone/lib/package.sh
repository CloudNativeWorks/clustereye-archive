#!/usr/bin/env bash
# package.sh — Validate an unpacked customer update package and stage from it.
# Needs common.sh, download.sh and rollback.sh.
#
# A package (tools/ce_update.py) is a directory with manifest.json, its
# signature manifest.json.asc, SHA256SUMS (vouched for by "files_sha256" in the
# manifest) and the files SHA256SUMS lists. The manifest keeps every value on
# its own line. Its "notes" are raw JSON text: never print them.
#
# An admin usually unpacks it as a normal user, who could still change the files
# after they were checked. So: import it, then validate and use only the copy.
#   dir=$(package::import "$unpacked") || exit 1
#   package::validate "$dir"

readonly PACKAGE_RELEASE_FPR="447CFB9BD464F747866117157E12CCDFEDF9400F"
readonly PACKAGE_RELEASE_KEY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/release-key.asc"

# Limits for importing from a directory that an unprivileged user owns. Today
# the API archive has 48 MB and the UI 9 MB.
readonly PACKAGE_MAX_FILE=$((300 * 1024 * 1024))
readonly PACKAGE_MAX_TOTAL=$((600 * 1024 * 1024))
readonly PACKAGE_MAX_META=$((1024 * 1024))   # SHA256SUMS, manifest, signature, listing
readonly PACKAGE_MAX_COUNT=200
readonly PACKAGE_READ_TIMEOUT=300            # seconds per file

package::present() { [[ -f "$1/manifest.json" ]]; }

# Prints a top-level manifest value, or nothing when the key is absent.
package::value() {
  sed -n -e "s/^  \"$2\": \"\(.*\)\",\{0,1\}\$/\1/p" \
         -e "s/^  \"$2\": \([0-9]*\),\{0,1\}\$/\1/p" "$1/manifest.json"
}

# Copies the package in <dir> to ${CE_UPGRADE_DIR}/package, readable and writable
# by root only, and prints that path. Replaces an earlier copy, so call it with
# the upgrade lock held. Dies, leaving no copy, when anything is wrong. The copy
# still has to be validated.
package::import() {
  local dir dest="${CE_UPGRADE_DIR}/package"
  dir=$(cd "$1" 2>/dev/null && pwd -P) || die "Package directory not found: $1"
  if [[ "$dir" != "$dest" ]]; then
    rm -rf "$dest"
    if ! (umask 077; package::_copy "$dir" "$dest"); then
      rm -rf "$dest"
      exit 1
    fi
  fi
  printf '%s\n' "$dest"
}

# Flushes the copy to the disk. The server finishes or undoes the upgrade with it
# when it starts after a power failure.
package::store() { # <dir>
  rollback::_sync "$1" && sync -- "$CE_UPGRADE_DIR" || die "Could not store the update package"
}

# The owner of <dir> may change it at any moment. So root never opens a path in
# it: each file is read as that owner, by name, into a file root creates here.
# Which names, comes from our own copy of SHA256SUMS, not from a directory
# listing.
package::_copy() {
  local dir="$1" dest="$2" uid owner name max size total=0
  read -r uid owner < <(stat -c '%u %U' -- "$dir") || die "Could not examine the package directory"
  [[ "$owner" != UNKNOWN ]] \
    || die "The package directory belongs to user id $uid, which has no name here. Fix: $(package::_owner_fix "$dir")"
  # Root may read here only where nobody else can exchange the directory, also
  # not during the lookup above.
  [[ "$uid" != 0 ]] || path::root_only "$dir" \
    || die "Other users could replace this package: $(plain_text <<< "${PATH_ERR:-${PATH_BAD[*]} does not belong to root alone}"). Use sudo to unpack it into a new directory below /root, or unpack it as the user who owns the directory"
  { install -d -m 0755 "$CE_UPGRADE_DIR" && mkdir "$dest"; } || die "Could not create $dest"

  package::_copy_file SHA256SUMS "$PACKAGE_MAX_META"
  local -A listed=()
  local -a files=()
  package::_read_list "$dest/SHA256SUMS"
  package::_check_source

  for name in manifest.json manifest.json.asc "${files[@]}"; do
    max=$PACKAGE_MAX_FILE
    case "$name" in manifest.json|manifest.json.asc) max=$PACKAGE_MAX_META ;; esac
    if (( max > PACKAGE_MAX_TOTAL - total )); then max=$((PACKAGE_MAX_TOTAL - total)); fi
    package::_copy_file "$name" "$max"
    size=$(stat -c %s "$dest/$name") || die "Could not examine the copy of $name"
    total=$((total + size))
  done
  package::_check_sums "$dest"
}

# package::_copy_file <name> <max bytes>; uses dir, dest and owner of _copy.
package::_copy_file() {
  if [[ "$1" == */* ]]; then mkdir -p "$dest/${1%/*}" || die "Could not create a directory for $1"; fi
  # noclobber: creates the file, never opens an existing one.
  (set -C; exec > "$dest/$1" || exit 1
   set +C; read_as "$owner" "$2" "$(package::_read_timeout)" cat -- "$dir/$1") \
    || die "Could not copy $1 from the package. If user $owner cannot read it: $(package::_owner_fix "$dir")"
}

package::_read_timeout() {
  if [[ "${CE_TESTING:-}" == 1 ]]; then
    printf '%s\n' "${CE_IMPORT_TIMEOUT:-$PACKAGE_READ_TIMEOUT}"
  else
    printf '%s\n' "$PACKAGE_READ_TIMEOUT"
  fi
}

# Refuses a source with links or files that do not belong to the package, for
# example of an older one unpacked there. Only a courtesy to the admin: they are
# not copied in any case. Uses dir, owner and listed of _copy.
package::_check_source() {
  local list entry shown rc=0
  list=$(mktemp) || die "Could not create a temporary file"
  package::_list_as "$owner" "$dir" > "$list" || rc=1
  while IFS= read -r -d '' entry; do
    printf -v shown '%q' "${entry:2}"
    [[ "$entry" == "f "?* ]] || { rm -f "$list"; die "Links and special files are not allowed in a package: $shown"; }
    [[ -n "${listed[${entry:2}]:-}" ]] \
      || { rm -f "$list"; die "File is not part of this package: $shown (unpack the package into a new, empty directory)"; }
  done < "$list"
  rm -f "$list"
  [[ $rc == 0 ]] || die "Could not list the package directory"
}

# Prints "<type> <path>", NUL-separated, for everything below <dir> that is not
# a directory; f is a regular file, o anything else. Runs as <user>.
package::_list_as() {
  read_as "$1" "$PACKAGE_MAX_META" "$(package::_read_timeout)" bash -c '
    shopt -s dotglob nullglob
    cd -- "$1" || exit 1
    walk() {
      local e
      for e in "$1"*; do
        if [[ -d "$e" && ! -L "$e" ]]; then walk "$e/"
        elif [[ -f "$e" && ! -L "$e" ]]; then printf "f %s\0" "$e" || exit 1
        else printf "o %s\0" "$e" || exit 1
        fi
      done
    }
    walk ""' list "$2"
}

package::_owner_fix() { # <dir>
  printf 'chown -R root:root %q && chmod -R go-w %q' "$1" "$1"
}

# Dies with a reason unless <dir> is a complete, unmodified release package that
# only root can change.
package::validate() {
  local dir
  # The physical path: a symlink to the package must not hide its contents.
  dir=$(cd "$1" 2>/dev/null && pwd -P) || die "Package directory not found: $1"
  package::present "$dir" || die "Not an update package: manifest.json is missing"
  package::_check_owner "$dir"
  package::_check_signature "$dir"
  package::_check_manifest "$dir"
  package::_check_files "$dir"
  log::ok "Package verified: api $(package::value "$dir" api_version), ui $(package::value "$dir" ui_version)"
}

package::_release_fpr() {
  if [[ "${CE_TESTING:-}" == 1 && -n "${CE_RELEASE_FPR:-}" ]]; then
    printf '%s\n' "$CE_RELEASE_FPR"
  else
    printf '%s\n' "$PACKAGE_RELEASE_FPR"
  fi
}

package::_check_signature() {
  local dir="$1" home status rc=0
  [[ -f "$dir/manifest.json.asc" ]] || die "The package is not signed: manifest.json.asc is missing"

  if ! command -v gpg &>/dev/null; then
    log::warn "gpg is not installed, so the ClusterEye signature was NOT checked."
    log::warn "Go on only if you compared the sha256 of the .ceupdate file with the published one before you copied it here."
    return 0
  fi

  home=$(mktemp -d)
  if ! gpg --homedir "$home" --batch --quiet --import "$PACKAGE_RELEASE_KEY" &>/dev/null; then
    rm -rf "$home"
    die "gpg on this server could not load the ClusterEye release key, so the signature was not checked"
  fi
  # --ignore-time-conflict: offline servers often have a clock that is behind.
  status=$(gpg --homedir "$home" --batch --ignore-time-conflict --status-fd 1 \
    --verify "$dir/manifest.json.asc" "$dir/manifest.json" 2>/dev/null) || rc=$?
  rm -rf "$home"
  if [[ $rc == 0 ]] && grep -qE "^\[GNUPG:\] VALIDSIG .* $(package::_release_fpr)\$" <<< "$status"; then
    return 0
  fi
  # ERRSIG ends in gpg's reason code, then the fingerprint on newer versions;
  # 9 is "unknown key", anything else (4: algorithm) means gpg could not check.
  if grep -E '^\[GNUPG:\] ERRSIG ' <<< "$status" | awk '$8 != 9 { found = 1 } END { exit !found }'; then
    die "gpg on this server could not check the package signature (it may not support ed25519 keys)"
  fi
  die "The package signature is not valid: manifest.json was not signed by ClusterEye or was changed"
}

package::_check_manifest() {
  local dir="$1" key
  [[ "$(package::value "$dir" format)" == 1 ]] \
    || die "Unsupported package format; this script reads format 1"
  for key in api_version ui_version rollback_floor_api; do
    [[ "$(package::value "$dir" "$key")" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
      || die "The package manifest has no valid $key"
  done
}

# Dies unless root owns the package directory and everything in it, and nobody
# else can write there. Links are left to _check_entries.
package::_check_owner() {
  local dir="$1" entry uid mode shown
  while IFS= read -r -d '' entry; do
    [[ -L "$entry" ]] && continue
    read -r uid mode < <(stat -c '%u %a' -- "$entry") || die "Could not examine the package directory"
    if [[ "$uid" != 0 ]] || (( 8#$mode & 8#022 )); then
      printf -v shown '%q' "${entry#"$dir"/}"
      log::err "Other users could change this package: $shown does not belong to root alone"
      die "Fix: $(package::_owner_fix "$dir")"
    fi
  done < <(package::_entries "$dir")
}

# Reads a SHA256SUMS file into the caller's listed[<name>] and files[], and dies
# unless it is well formed. The manifest files count as listed.
package::_read_list() {
  local line name
  listed=([manifest.json]=1 [manifest.json.asc]=1 [SHA256SUMS]=1)
  files=()
  while IFS= read -r line; do
    [[ "$line" =~ ^[0-9a-f]{64}\ \ ([A-Za-z0-9_][A-Za-z0-9._/-]*)$ ]] || die "SHA256SUMS has a malformed line"
    name="${BASH_REMATCH[1]}"
    case "/$name/" in *//*|*/./*|*/../*) die "SHA256SUMS has a malformed path" ;; esac
    [[ -z "${listed[$name]:-}" ]] || die "SHA256SUMS lists a file twice: $name"
    listed[$name]=1
    files+=("$name")
    [[ ${#files[@]} -le $PACKAGE_MAX_COUNT ]] || die "SHA256SUMS lists more than $PACKAGE_MAX_COUNT files"
  done < "$1"
  for name in upgrade.sh api/clustereye-api.gz ui/clustereye.tar.gz; do
    [[ -n "${listed[$name]:-}" ]] || die "The package is incomplete: $name is missing"
  done
}

# Dies unless <dir> holds only what its SHA256SUMS lists, as regular files.
package::_check_entries() {
  local dir="$1" name entry shown
  for name in manifest.json manifest.json.asc SHA256SUMS; do
    [[ -f "$dir/$name" && ! -L "$dir/$name" ]] || die "Not a complete update package: $name is missing or a link"
  done
  local -A listed=()
  local -a files=()
  package::_read_list "$dir/SHA256SUMS"

  while IFS= read -r -d '' entry; do
    [[ -d "$entry" && ! -L "$entry" ]] && continue
    name="${entry#"$dir"/}"
    printf -v shown '%q' "$name"
    [[ -f "$entry" && ! -L "$entry" ]] || die "Links and special files are not allowed in a package: $shown"
    [[ -n "${listed[$name]:-}" ]] \
      || die "File is not part of this package: $shown (unpack the package into a new, empty directory)"
  done < <(package::_entries "$dir")
}

package::_check_files() {
  [[ "$(sha256sum < "$1/SHA256SUMS" 2>/dev/null | cut -d' ' -f1)" == "$(package::value "$1" files_sha256)" ]] \
    || die "SHA256SUMS is missing or does not match the package manifest"
  package::_check_entries "$1"
  package::_check_sums "$1"
}

package::_check_sums() {
  local bad
  bad=$(cd "$1" && LC_ALL=C sha256sum --quiet --strict -c SHA256SUMS 2>/dev/null) \
    || die "The package is damaged or was changed: ${bad%%$'\n'*}"
}

# <dir>/ and everything below it, NUL-separated. "**" does not descend into symlinks.
package::_entries() (
  shopt -s globstar dotglob nullglob
  printf '%s\0' "$1"/**
)

# True when version $1 is older than $2, comparing the three numbers.
package::_older() {
  local -a a b
  local i
  IFS=. read -r -a a <<< "${1%%[-+]*}"
  IFS=. read -r -a b <<< "${2%%[-+]*}"
  for i in 0 1 2; do
    if (( 10#${a[i]} < 10#${b[i]} )); then return 0; fi
    if (( 10#${a[i]} > 10#${b[i]} )); then return 1; fi
  done
  return 1
}

# Dies when a component is older than the installed one, or none is newer.
# An installed version that root-owned files do not tell cannot be compared:
# a console run warns and continues (an old server's first upgrade has to work),
# CE_UNATTENDED=1 refuses. The old marker can only add a refusal.
package::check_newer() {
  local dir="$1" comp installed offered hint newer=0
  for comp in api ui; do
    offered=$(package::value "$dir" "${comp}_version")
    installed=$(download::installed_version "$comp")
    if [[ -z "$installed" ]]; then
      hint=$(download::hinted_version "$comp")
      if [[ -n "$hint" ]] && package::_older "$offered" "$hint"; then
        die "The package is older than this server: ${comp} ${hint} seems to be installed, the package has ${offered}"
      fi
      [[ "${CE_UNATTENDED:-}" != 1 ]] \
        || die "The installed ${comp} version could not be confirmed; run this upgrade from the server's console"
      log::warn "The installed ${comp} version could not be confirmed (${hint:-no version found})."
      log::warn "Continuing with ${comp} ${offered}. Stop now if this server already runs a newer one."
      newer=1
    elif package::_older "$offered" "$installed"; then
      die "The package is older than this server: ${comp} ${installed} is installed, the package has ${offered}"
    elif package::_older "$installed" "$offered"; then
      newer=1
    fi
  done
  [[ $newer == 1 ]] || die "The versions in this package are already installed"
}

# Writes the packaged API binary to ${BINARY_DEST}.new.
package::stage_api() {
  if ! gzip -dc "$1/api/clustereye-api.gz" > "${BINARY_DEST}.new"; then
    rm -f "${BINARY_DEST}.new"
    die "Could not unpack the API binary"
  fi
  chown root:root "${BINARY_DEST}.new"
  chmod 0755 "${BINARY_DEST}.new"
  log::ok "API binary staged (v$(package::value "$1" api_version))"
}

# Unpacks the packaged UI to ${FRONTEND_DEST}.new.
package::stage_ui() {
  download::_unpack_ui "$1/ui/clustereye.tar.gz"
  log::ok "UI assets staged (v$(package::value "$1" ui_version))"
}
