#!/usr/bin/env bash
# kill -9 after every command from the snapshot to the end of the run, also in
# the restore. The next run must end with one complete, working version.
#
# mv, cp, rm, sync, systemctl, ... are wrapped: from the first call that names
# previous.new, or stops the API, the wrapper counts the calls, and after the
# chosen one kills the whole run, as a power failure does.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
BIN=/usr/local/bin/clustereye-api
W="$T/wrap"; mkdir -p "$W"
PKG=/root/pkg-faults; make_package "$PKG" 1.6.82 1.6.91

for c in mv cp rm sync mkdir install chown chmod systemctl nginx; do
  real=$(command -v $c)
  cat > "$W/$c" <<SH
#!/bin/bash
"$real" "\$@"; rc=\$?
case "\$*" in *previous.new*|"stop clustereye-api") touch $T/counting ;; esac
# Not what only reads, or belongs to the fakes or a temporary directory.
case "\$*" in show*|is-active*|*/run/ce-test/*|"-rf /tmp/"*) exit \$rc ;; esac
if [[ -e $T/counting && -s $T/victim ]]; then
  n=\$((\$(cat $T/calls) + 1)); echo \$n > $T/calls
  echo "\$n $c \$*" >> $T/calls.log
  if [[ \$n == "\$(cat $T/kill-at)" ]]; then kill -KILL -- "-\$(cat $T/victim)"; fi
fi
exit \$rc
SH
  chmod 0755 "$W/$c"
done

# killed <n>: runs the upgrade in its own process group; "0" never kills.
killed() {
  echo 0 > "$T/calls"; echo "$1" > "$T/kill-at"; : > "$T/calls.log"; : > "$T/victim"; rm -f "$T/counting"
  OUT="$(PATH="$W:$PATH" setsid -w bash -c 'echo $$ > "$1"; exec bash "$2" --no-backup' x "$T/victim" "$PKG/upgrade.sh" 2>&1)"; RC=$?
  : > "$T/victim"; LEFT_PHASE=$(phase)
}
fresh() { install_old 1.6.81 1.6.90; state > "$T/before"; cp $BIN "$T/old-api"; }
# The snapshot that a restore would use must be the old version, whole.
snapshot_good() {
  cmp -s "$T/old-api" $U/previous/clustereye-api && grep -q '"1.6.90"' $U/previous/web/version.json && grep -q "'1.6.90'" $U/previous/web/config.js
}
new_verified() {
  [[ "$(served_api)" == *'"1.6.82"'* && "$(served_ui)" == *'"1.6.91"'* && "$(marker)" == "api=1.6.82 ui=1.6.91 " && ! -e $U/in-progress ]] \
    && [[ "$(ls -d /usr/share/clustereye/web* $BIN*)" == "$BIN"$'\n'"/usr/share/clustereye/web" ]] && /usr/sbin/nginx -t 2>/dev/null
}

did() { grep -qE -- "$1" "$T/calls.log"; }   # in the run that was killed
# What the next run has to do, from what the killed one had done:
#   upgrade   nothing was switched yet, or the restore was complete
#   restore   first put the old version back
#   finish    the new version is complete and runs: only finish
#   nothing   the upgrade was complete
expected() { # <ok|crash> <stays|reboots>
  if ! did ' mv -fT .*/in-progress\.tmp '; then echo upgrade
  elif did ' rm -f .*/in-progress$'; then if [[ $1 == ok ]]; then echo nothing; else echo upgrade; fi
  elif [[ $1 == crash ]]; then echo restore
  # At boot systemd starts the new API, and nginx loads the new configuration.
  elif [[ $2 == reboots ]] && did ' install .* /etc/nginx/conf\.d/clustereye\.conf$'; then echo finish
  elif did ' systemctl start clustereye-api$'; then echo finish
  else echo restore; fi
}
next_run() { run bash "$PKG/upgrade.sh" --no-backup; }
said_back() { grep -c 'previous version is back:' <<< "$OUT"; }

# every <ok|crash> <stays|reboots>: kills after each call of an upgrade to a
# healthy or a crashing API. What ran goes on running, or the server boots.
# Calls that another pass covers are left out: "crash" begins with the start of
# the new API, "reboots" with in-progress.
every() {
  local n=0 total bad=0 last want seen="" from=""
  fresh; api_behaviour "$1" 1.6.82; killed 0; total=$(cat "$T/calls")
  if [[ $1 == crash ]]; then from='systemctl start clustereye-api'; elif [[ $2 == reboots ]]; then from='in-progress\.tmp /'; fi
  [[ -z "$from" ]] || n=$(($(grep -m 1 "$from" "$T/calls.log" | cut -d' ' -f1) - 1))
  [[ $2 == reboots ]] || sed "s/^/      $1: /" "$T/calls.log" | cut -c 1-150
  [[ $total -gt 15 && $n -ge 0 ]]; check "$1, $2: the wrappers see the steps" $?
  while (( ++n <= total + 20 )); do   # the number of status.json updates varies
    fresh; api_behaviour "$1" 1.6.82; killed $n
    last="step $n ($(tail -n 1 "$T/calls.log"))"
    if [[ $RC != 137 ]]; then
      # It ended by itself, before call n; one update less than the run before is possible.
      (( n > total - 10 && n > $(cat "$T/calls") )) || { bad=1; check "$1, $2: killed after $last" 1; }
      break
    fi
    if [[ $2 == reboots ]]; then
      systemctl stop clustereye-api; systemctl stop nginx; systemctl start nginx; systemctl start clustereye-api
    fi
    want=$(expected "$1" "$2"); [[ "$seen" == *" $want"* ]] || seen+=" $want"
    if [[ $want == upgrade ]]; then
      state | diff "$T/before" - > /dev/null && [[ ! -e $U/in-progress ]] || { bad=1; check "$1, $2, $last: the old version, unchanged" 1; }
    elif [[ $want != nothing ]]; then
      [[ -e $U/in-progress && $LEFT_PHASE != "done" ]] && snapshot_good || { bad=1; check "$1, $2, $last: in-progress, and the snapshot is whole" 1; }
    fi
    next_run
    if [[ $1 == crash ]]; then   # it still crashes, so this run restores once more
      [[ $RC == 3 && $(said_back) == $([[ $want == restore ]] && echo 2 || echo 1) ]] && state | diff "$T/before" - > /dev/null \
        || { bad=1; check "$1, $2, $last: $want" 1; }
      api_behaviour ok 1.6.82; next_run; want=upgrade
    fi
    case $want in
      upgrade) [[ $RC == 0 && $(said_back) == 0 && "$OUT" != *"interrupted"* ]] ;;
      restore) [[ $RC == 0 && $(said_back) == 1 && "$OUT" != *"interrupted upgrade is now complete"* ]] ;;
      finish)  [[ $RC == 0 && $(said_back) == 0 && "$OUT" == *"interrupted upgrade is now complete"* ]] ;;
      nothing) [[ $RC == 1 && "$OUT" == *"already installed"* ]] ;;
    esac && [[ $want == nothing || "$(phase)" == done ]] && new_verified && snapshot_good || { bad=1; check "$1, $2, $last: $want" 1; }
  done
  OUT=""; check "$1, $2: killed after each step up to $((n - 1)), the next run does exactly what it has to:$seen" $bad
}
every ok stays
every ok reboots
every crash stays

# The same kills, and then only --recover: it does that part, and no upgrade.
recover_every() {
  local n=0 bad=0 last want rc seen="" old p
  while (( ++n <= 200 )); do
    fresh; killed $n; [[ $RC == 137 ]] || break
    last="step $n ($(tail -n 1 "$T/calls.log"))"; want=$(expected ok stays); [[ "$seen" == *" $want"* ]] || seen+=" $want"
    case $want in restore) rc=3 old=1 p=rolled_back ;; upgrade) rc=0 old=1 p=failed ;; *) rc=0 old=0 p="done" ;; esac
    run bash "$PKG/upgrade.sh" --recover
    [[ $RC == "$rc" && "$(phase)" == "$p" && ! -e $U/in-progress && "$OUT" != *"Upgrading ClusterEye"* ]] \
      && if [[ $old == 1 ]]; then state | diff "$T/before" - > /dev/null && [[ "$(served_api)" == *'"1.6.81"'* ]]; else new_verified; fi \
      || { bad=1; check "--recover, $last: $want" 1; }
  done
  OUT=""; [[ $bad == 0 && $n -gt 40 && "$seen" == *upgrade*restore*finish*nothing* ]]; check "--recover after a kill at each of $((n - 1)) steps:$seen" $?
}
recover_every

# Killed before the new API starts, and the next run's restore killed as well,
# at every step of it.
fresh; killed 0; K=$(grep -m 1 'systemctl reload nginx' "$T/calls.log" | cut -d' ' -f1)
n=0 bad=0
while (( ++n <= 80 )); do
  fresh; killed "$K"; killed $n
  [[ $RC == 137 ]] || break
  next_run
  [[ $RC == 0 ]] && new_verified && snapshot_good || { bad=1; check "restore killed after step $n ($(tail -n 1 "$T/calls.log"))" 1; }
  [[ $(said_back) == 1 ]] || break   # this kill was after the restore
done
OUT=""; [[ $bad == 0 && $n -gt 8 ]]; check "restore itself killed at each of its $((n - 1)) steps: the next run finishes it" $?
finish
