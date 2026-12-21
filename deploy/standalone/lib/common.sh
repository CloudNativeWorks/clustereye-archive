#!/usr/bin/env bash
# common.sh — Shared helpers for ClusterEye standalone installer
set -Eeuo pipefail

# ── Colors ──────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; BOLD=''; NC=''
fi

# ── Paths ───────────────────────────────────────────────
# Root-owned upgrade state: versions marker, status.json, previous files, backups.
readonly CE_UPGRADE_DIR="/var/lib/clustereye-upgrade"

# ── Logging ─────────────────────────────────────────────
# A message that cannot be printed, because the terminal is gone, is no failure.
log::info()  { printf "${BLUE}[INFO]${NC}  %s\n" "$*" 2>/dev/null || true; }
log::ok()    { printf "${GREEN}[OK]${NC}    %s\n" "$*" 2>/dev/null || true; }
log::warn()  { printf "${YELLOW}[WARN]${NC}  %s\n" "$*" >&2 2>/dev/null || true; }
log::err()   { printf "${RED}[ERR]${NC}   %s\n" "$*" >&2 2>/dev/null || true; }
log::step()  { printf "\n${BOLD}${CYAN}[STEP]${NC}  ${BOLD}%s${NC}\n" "$*" 2>/dev/null || true; }

# Leaves the reason in DIE_REASON for an EXIT trap.
die() {
  log::err "$@"
  DIE_REASON="$*"
  exit 1
}

# ── Guards ──────────────────────────────────────────────
require_root() {
  [[ $EUID -eq 0 ]] || die "This script must be run as root (use sudo)."
}

require_cmd() {
  command -v "$1" &>/dev/null || die "Required command '$1' not found."
}

# ── Utilities ───────────────────────────────────────────
rand_hex() {
  local bytes="${1:-32}"
  openssl rand -hex "$bytes" 2>/dev/null || head -c "$bytes" /dev/urandom | od -An -vtx1 | tr -d ' \n'
}

wait_for_tcp() {
  local host="$1" port="$2" timeout="${3:-30}" elapsed=0
  while ! (echo >/dev/tcp/"$host"/"$port") 2>/dev/null; do
    sleep 1
    elapsed=$((elapsed + 1))
    if [[ $elapsed -ge $timeout ]]; then
      return 1
    fi
  done
  return 0
}

retry() {
  local attempts="$1" delay="$2"; shift 2
  local i
  for ((i = 1; i <= attempts; i++)); do
    if "$@"; then return 0; fi
    [[ $i -lt $attempts ]] && sleep "$delay"
  done
  return 1
}

render_template() {
  local template="$1" dest="$2" allowlist="$3"
  envsubst "$allowlist" < "$template" > "${dest}.tmp"
  mv -f "${dest}.tmp" "$dest"
}

# True when <text> is well-formed UTF-8 (RFC 3629, checked byte by byte).
readonly UTF8_LINE='^(?:[\x00-\x7F]|[\xC2-\xDF][\x80-\xBF]|\xE0[\xA0-\xBF][\x80-\xBF]|[\xE1-\xEC\xEE\xEF][\x80-\xBF]{2}|\xED[\x80-\x9F][\x80-\xBF]|\xF0[\x90-\xBF][\x80-\xBF]{2}|[\xF1-\xF3][\x80-\xBF]{3}|\xF4[\x80-\x8F][\x80-\xBF]{2})*+$'
is_utf8() {
  local rc=0
  # grep -v finds a malformed line: 1 = none, 2 = grep itself failed.
  LC_ALL=C grep -qavP "$UTF8_LINE" <<< "$1" 2>/dev/null || rc=$?
  [[ $rc == 1 ]]
}

# Filters text of unprivileged users for root's terminal: no control characters
# but tab and newline, 8-bit (C1) ones included.
plain_text() {
  local text
  text=$(LC_ALL=C tr -d '\000-\010\013-\037\177')
  if is_utf8 "$text"; then
    LC_ALL=C sed 's/\xc2[\x80-\x9f]//g' <<< "$text"
  else
    LC_ALL=C tr -cd '\011\012\040-\176' <<< "$text"
  fi
}

# job_runs <pid>: true while that background job of this shell runs. Ask before
# sending it a signal: the PID of a job that ended can belong to anybody.
job_runs() {
  [[ $'\n'"$(jobs -rp)"$'\n' == *$'\n'"$1"$'\n'* ]]
}

# run_as [--stdin] [--timeout <s>] [--pid-file <f>] <user> <cmd...>: runs a command as another
# user. The only place that may call runuser. That user may be hostile and can
# take over its own processes, so the child gets a new session, no terminal and
# no other open file of root's (through a terminal it could type commands as
# root).
#   stdin   /dev/null; with --stdin the caller's pipe or file
#   stdout  passed through
#   stderr  its end is printed after a failure, as plain text; none when a
#           process that the command left behind still holds it open
#   result  the command's exit code; exported variables are kept
#   --pid-file  receives the process to send TERM to, which ends the command
#               (runuser then kills it 2 s later if needed); emptied at the end
run_as() {
  local opts=() stdin=0 limit=() pid_file="" work reader i fd rc=0
  while [[ "${1:-}" == --* ]]; do
    case "$1" in
      --stdin) stdin=1; opts+=("$1") ;;
      # TERM makes runuser kill its child, with KILL 2 s later if needed.
      --timeout) limit=(timeout -k 5 "$2"); opts+=("$1" "$2"); shift ;;
      --pid-file) pid_file="$2"; opts+=("$1" "$2"); shift ;;
    esac
    shift
  done
  if [[ -t 1 ]]; then
    run_as ${opts[@]+"${opts[@]}"} "$@" | cat || return "${PIPESTATUS[0]}"
    return 0
  fi
  work=$(mktemp -d) || return 1
  mkfifo -m 0600 "$work/pipe" || { rm -rf "$work"; return 1; }
  # Only the end of stderr reaches root's disk.
  tail -c 4096 < "$work/pipe" > "$work/err" &
  reader=$!
  (
    user="$1"; shift
    if [[ -n "$pid_file" ]]; then echo "$BASHPID" > "$pid_file"; fi
    if [[ $stdin == 0 || -t 0 ]]; then exec < /dev/null; fi
    for fd in /proc/self/fd/*; do
      fd=${fd##*/}
      if (( fd > 2 )); then exec {fd}>&-; fi
    done
    exec ${limit[@]+"${limit[@]}"} setsid -w runuser -u "$user" -- "$@"
  ) 2> "$work/pipe" || rc=$?
  [[ -z "$pid_file" ]] || : > "$pid_file"
  for ((i = 0; i < 100; i++)); do
    job_runs "$reader" || break
    sleep 0.02 || true
  done
  if job_runs "$reader"; then kill -KILL "$reader" 2>/dev/null || true; fi
  wait "$reader" 2>/dev/null || true
  if [[ $rc != 0 && -s "$work/err" ]]; then tail -n 20 "$work/err" | plain_text >&2; fi
  rm -rf "$work"
  return "$rc"
}

as_clustereye() {
  local opts=()
  if [[ "${1:-}" == --stdin ]]; then opts=(--stdin); shift; fi
  run_as ${opts[@]+"${opts[@]}"} clustereye "$@"
}

# read_as <user> <max bytes> <seconds> <cmd...>: prints the command's output.
# Returns 1, with the reason printed, when the command fails, takes longer or
# prints more. Both limits hold on root's side of the pipe, where <user> cannot
# stop or change them. Output printed before a failure is incomplete: drop it.
read_as() {
  local user="$1" max="$2" secs="$3" st=(0 0); shift 3
  # The second timeout is for a process that keeps the pipe open after all.
  run_as --timeout "$secs" "$user" "$@" \
    | timeout -k 1 "$((secs + 8))" bash -c \
        'head -c "$1" || exit 2; [ "$(head -c 1 | wc -c)" -eq 0 ] || exit 3' limit "$max" \
    || st=("${PIPESTATUS[@]}")
  case "${st[1]}:${st[0]}" in
    0:0) return 0 ;;
    3:*) log::err "Reading as user ${user}: more than ${max} bytes" ;;
    124:*|137:*|0:124|0:137) log::err "Reading as user ${user}: timed out after ${secs} s" ;;
    0:*) log::err "Reading as user ${user} failed" ;;
    *)   log::err "Could not store what user ${user} sent (disk full?)" ;;
  esac
  return 1
}

# write_as_clustereye <dest> <mode>: atomically replaces <dest> with stdin, as
# the unprivileged user. Root must not write into /etc/clustereye itself: its
# owner could turn any path there into a link to a system file.
write_as_clustereye() {
  local secs=10 st=(0 0)
  # That user can stop its shell or leave a process behind that keeps the pipe
  # open. So root's side ends both the child and the reader of our own stdin,
  # and nobody waits for the child's output.
  timeout -k 1 "$((secs + 8))" cat | run_as --stdin --timeout "$secs" clustereye sh -c '
    set -e
    tmp=$(mktemp "$1.XXXXXX")
    trap "rm -f \"\$tmp\"" EXIT
    cat > "$tmp"
    chmod "$2" "$tmp"
    mv -fT "$tmp" "$1"' sh "$1" "$2" > /dev/null || st=("${PIPESTATUS[@]}")
  case "${st[1]}" in
    0) [[ "${st[0]}" == 0 ]] || { log::err "Could not read what to write to $1"; return 1; } ;;
    124|137) log::err "Writing $1 as user clustereye: timed out after ${secs} s"; return 1 ;;
    *) return 1 ;;
  esac
}

# path::root_only <path>: true when nobody but root can change what <path> leads
# to: it, every directory on the way and every directory that a link on the way
# passes through belong to root and are not writable by group or others. Sticky
# directories such as /tmp count as writable. A relative path starts at the
# current directory and may not contain links or "..".
# When false, PATH_ERR says why the path cannot be followed, or PATH_BAD lists
# what others could change.
# Nobody can interfere with a true answer: each directory was already out of
# their reach when the next one was looked up in it.
path::root_only() {
  local rest="$1" cur="" part target hops=0
  PATH_BAD=() PATH_ERR=""
  [[ "$rest" == /* ]] || cur=.
  path::_judge "${cur:-/}" || return 1
  while [[ "$rest" == *[!/]* ]]; do
    while [[ "$rest" == /* ]]; do rest="${rest#/}"; done
    part="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    case "$part" in
      .) continue ;;
      ..) [[ "$cur" != .* ]] || { PATH_ERR="it leads through \"..\""; return 1; }
          cur="${cur%/*}"; continue ;;
    esac
    if [[ -L "$cur/$part" ]]; then
      [[ "$cur" != .* ]] || { PATH_ERR="it leads through the link $cur/$part"; return 1; }
      (( ++hops <= 40 )) || { PATH_ERR="too many links in $1"; return 1; }
      target=$(readlink -- "$cur/$part") || { PATH_ERR="$cur/$part cannot be read"; return 1; }
      [[ "$target" != /* ]] || cur=""
      rest="$target/$rest"
    else
      cur+="/$part"
      path::_judge "$cur" || return 1
    fi
  done
  [[ ${#PATH_BAD[@]} == 0 ]]
}

path::_judge() {
  local uid mode
  read -r uid mode < <(stat -c '%u %a' -- "$1" 2>/dev/null || true) || { PATH_ERR="$1 does not exist"; return 1; }
  if [[ "$uid" != 0 ]] || (( 8#$mode & 8#022 )); then
    [[ " ${PATH_BAD[*]:-} " == *" $1 "* ]] || PATH_BAD+=("$1")
  fi
}

# pg::dirs <tool>: prints the directories that have this PostgreSQL tool: those
# of Debian's and PGDG's versions, then the one in PATH. PGDG for RHEL links only
# some tools into /usr/bin, and pg_isready is not one of them.
pg::dirs() {
  local dir path
  path=$(type -P "$1" || true)
  for dir in /usr/lib/postgresql/*/bin /usr/pgsql-*/bin "${path%/*}"; do
    if [[ -n "$dir" && -x "$dir/$1" ]]; then printf '%s\n' "$dir"; fi
  done
}

# ── apt ─────────────────────────────────────────────────
# A new Ubuntu installs its updates in the minutes after the first boot, and they
# can begin at any time later. They are never stopped: every call here waits for
# them, for up to this many seconds.
readonly APT_LOCK_LIMIT=$([[ "${CE_TESTING:-}" == 1 ]] && echo "${CE_APT_LOCK_LIMIT:-900}" || echo 900)

# Prints who holds one of apt's locks, as "<name> (process <n>)", or returns 1. An
# open lock file is not enough, and fuser is not on every server.
apt::_lock_holder() {
  local file inode pid name files
  for file in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock; do
    inode=$(stat -c %i -- "$file" 2>/dev/null) || continue
    for pid in $(awk -v i="$inode" '$2 == "POSIX" && $6 ~ (":" i "$") && $5 > 0 { print $5 }' /proc/locks 2>/dev/null); do
      # Another file system can have the same number. Without the right to look,
      # as in some containers, the number is enough.
      files=$(find "/proc/$pid/fd" -mindepth 1 -printf '%l\n' 2>/dev/null) || true
      [[ -z "$files" || $'\n'"$files"$'\n' == *$'\n'"$file"$'\n'* ]] || continue
      name=$(plain_text 2>/dev/null < "/proc/$pid/comm") || name=""
      printf '%s (process %s)\n' "${name:-unknown}" "$pid"
      return 0
    done
  done
  return 1
}

# Waits until nobody uses apt or dpkg, with a line each minute. Stops after
# APT_LOCK_LIMIT seconds, counted from <start>.
apt::wait_for_lock() { # [<start>]
  local start="${1:-$SECONDS}" told="" holder waited
  while holder=$(apt::_lock_holder); do
    waited=$((SECONDS - start))
    if (( waited >= APT_LOCK_LIMIT )); then
      die "apt is still in use by ${holder} after $((APT_LOCK_LIMIT / 60)) minutes. Wait until it has finished (it is not stopped from here), then run the same command again"
    fi
    if [[ -z "$told" ]]; then
      log::info "apt is in use by ${holder}, probably the automatic updates. Waiting until it has finished, for up to $((APT_LOCK_LIMIT / 60)) minutes"
      told=$SECONDS
    elif (( SECONDS - told >= ${CE_APT_LOCK_TELL:-60} )); then
      log::info "Still waiting ($((waited / 60)) min): apt is in use by ${holder}"
      told=$SECONDS
    fi
    sleep 2
  done
  if [[ -n "$told" ]]; then log::ok "apt is free again"; fi
}

# Runs a command that uses apt, and again when another one was quicker to take a
# lock: apt itself waits for dpkg's locks only, not for those of "update". The
# output goes to APT_OUT; returns the command's result.
apt::_run() {
  local start=$SECONDS rc
  while :; do
    apt::wait_for_lock "$start"
    rc=0
    APT_OUT=$(DEBIAN_FRONTEND=noninteractive "$@" 2>&1 < /dev/null) || rc=$?
    [[ $rc != 0 ]] || return 0
    # The path, because the words depend on the language.
    grep -qE '^E: .*/var/(lib/dpkg/lock|lib/apt/lists/lock|cache/apt/archives/lock)' <<< "$APT_OUT" \
      && (( SECONDS - start < APT_LOCK_LIMIT )) || return "$rc"
    sleep 2
  done
}

# apt::get <argument...>: apt-get. Its own waiting is short, so that this script
# can say what it waits for.
apt::get() { apt::_run apt-get -o DPkg::Lock::Timeout=60 "$@"; }

# Shows what apt said in the last call.
apt::show_output() { tail -n 30 <<< "${APT_OUT:-}" | plain_text >&2; }
apt::fail() { apt::show_output; die "$@"; }

# Install Debian packages with one automatic retry after refreshing the apt
# index when the cache is stale (404/Failed-to-fetch from the archive).
apt::install() {
  if apt::get install -y -qq "$@"; then return 0; fi
  if grep -qE '404 +Not Found|Failed to fetch' <<< "$APT_OUT"; then
    log::warn "apt cache stale — refreshing and retrying $*"
    apt::get update -qq || true
    if apt::get install -y -qq "$@"; then return 0; fi
    apt::fail "apt install failed after retry: $*"
  fi
  apt::fail "apt install failed: $*"
}

# ── Checks of an external InfluxDB or ClickHouse ────────
# ClusterEye runs without both, and the API connects again by itself, so a server
# that does not answer now is a warning. It is a refusal when InfluxDB answered
# and says that it cannot work like this: that stays so until somebody corrects
# it, and on the command line that is easy. Settings that an installed server
# already has are never a reason to refuse.
EXTERNAL_NOTES=()   # what the summary at the end repeats

external::warn() {
  log::warn "$@"
  EXTERNAL_NOTES+=("$*")
}

external::refuse() { # <1 for settings that were there before> <reason>
  if [[ "$1" == 1 ]]; then external::warn "$2"; return 0; fi
  die "$2. Nothing of ClusterEye was installed or changed"
}

# external::ask <function>: runs it in a shell of its own for at most 25 s and
# prints up to 4 KB of its output. What it needs is in exported variables, as the
# arguments of a process are visible to everybody. On an installed server it runs
# as clustereye, who can write those settings.
external::ask() {
  local code
  code="$(declare -f "$1"); $1"
  if [[ -f "$SECRETS_FILE" ]]; then
    (cd / && read_as clustereye 4096 25 bash -c "$code") || true
  else
    (cd / && timeout -k 2 25 bash -c "$code" 2> /dev/null < /dev/null | head -c 4096) || true
  fi
}

# ── ERR trap ────────────────────────────────────────────
_err_trap() {
  local exit_code=$? line_no="${BASH_LINENO[0]}" cmd="${BASH_COMMAND}"
  log::err "Command failed (exit $exit_code) at line $line_no: $cmd"
}
trap _err_trap ERR
