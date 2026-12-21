#!/usr/bin/env bash
# exit_code in status.json: the same as the exit code of the run, however it ends.
source /repo/scripts/test-upgrade/helpers.sh
U=/var/lib/clustereye-upgrade
PKG=/root/pkg; make_package "$PKG" 1.6.82 1.6.91
export CE_VERIFY_SETTLE=1
fresh() { install_old 1.6.81 1.6.90; }
upgrade() { run bash "$PKG/upgrade.sh" --no-backup; }
recover() { run bash "$PKG/upgrade.sh" --recover; }
ends() { OUT+=$'\n'"rc=$RC $(cat $U/status.json)"; [[ $RC == "$1" && "$(phase)" == "$2" && "$(exit_code)" == "$1" ]] && python3 -m json.tool $U/status.json > /dev/null; check "$3: $1" $?; }
signal() { # <signal> <command> <pattern>: sent to the script when it calls <command> with arguments like <pattern>
  local real; real=$(type -P "$2")
  rm -f "$T/sent"; fake "$2" <<< "case \"\$*\" in $3) [[ -e $T/sent ]] || { touch $T/sent; kill -$1 \"\$(cat $T/main)\"; sleep 1; } ;; esac; exec $real \"\$@\""
  OUT="$(bash -c 'echo $$ > "$1"; shift; exec "$@"' x "$T/main" "${@:4}" 2>&1)"; RC=$?; no_fakes
}

fresh; upgrade; ends 0 "done" "an upgrade"
upgrade; ends 1 failed "refused, nothing changed"
fresh; (while :; do exit_code 2> /dev/null; sleep 0.2; done > "$T/codes") & watcher=$!
api_behaviour crash 1.6.82; upgrade; sleep 0.5; kill $watcher; ends 3 rolled_back "failed, and the previous version is back"
[[ "$(grep -v '^$' "$T/codes" | uniq | tr '\n' ' ')" == "null 3 " ]]; check "null until it ends" $?
fresh; api_behaviour crash 1.6.82; (until grep -q '^start clustereye-api' "$T/systemctl.log"; do sleep 0.1; done; api_behaviour crash 1.6.81) & upgrade; wait $!; ends 4 failed "could not go back"
recover; ends 4 failed "--recover, still not"
api_behaviour ok 1.6.81; recover; ends 3 rolled_back "--recover, now it is back"
recover; [[ $RC == 0 && "$(phase) $(exit_code)" == "rolled_back 3" ]]; check "--recover with nothing to do leaves what the last run said" $?
for s in HUP INT TERM; do
  fresh; signal $s gzip '*clustereye-api.gz*' bash "$PKG/upgrade.sh" --no-backup; ends 1 failed "SIG$s before anything was changed"
done
for s in HUP TERM; do
  fresh; signal $s systemctl 'start\ clustereye-api*' bash "$PKG/upgrade.sh" --no-backup; ends 3 rolled_back "SIG$s after the switch"
done
fresh; cut_off rm '*/in-progress' bash "$PKG/upgrade.sh" --no-backup; [[ $RC == 137 && "$(exit_code)" == null ]]; check "killed: null, because the run has not ended" $?
recover; ends 0 "done" "--recover finishes it"
fresh; cut_off systemctl 'reset-failed*' bash "$PKG/upgrade.sh" --no-backup; recover; ends 3 rolled_back "--recover undoes it"
fresh; cut_off mv '*status.json.done*' bash "$PKG/upgrade.sh" --no-backup; run bash "$PKG/upgrade.sh" --recover; OUT+=$'\n'"$(cat $U/status.json)"; [[ $RC == 0 && "$(phase)" == failed && "$(exit_code)" == null ]]; check "cut off late, nothing left of it: failed, and null for not known" $?
# Something kills the restore itself.
fresh; api_behaviour crash 1.6.82; real=$(type -P systemctl)
fake systemctl <<< "case \"\$*\" in 'start clustereye-api') echo x >> $T/starts; [[ \$(wc -l < $T/starts) != 2 ]] || kill -KILL \$PPID ;; esac; exec $real \"\$@\""
rm -f "$T/starts"; upgrade; no_fakes; ends 4 failed "a restore that ended in the middle"; [[ -e $U/in-progress ]]; check "and it can be recovered" $?
recover; ends 3 rolled_back "which it is"
# Another run has the lock: its status stays.
cp $U/status.json "$T/status"; exec 8>> $U/lock; flock 8; upgrade; flock -u 8; exec 8>&-; [[ $RC == 1 ]] && cmp -s "$T/status" $U/status.json; check "refused because another run has the lock: the file is that run's" $?
# The disk is full: the end of an earlier run must not stand for this one.
for m in package curl; do
  fresh; lib progress::set "done"; rm -rf /root/pkg-full; cp -R "$PKG" /root/pkg-full
  if [[ $m == curl ]]; then cp -R "$SRC" "$T/full"; d="$T/full"; o="--api-version=1.6.82"; else d=/root/pkg-full; o=--no-backup; fi
  mkdir $U/status.json.tmp $U/status.json.done.tmp   # nothing can be written
  run bash "$d/upgrade.sh" $o; rm -rf $U/status.json*.tmp; OUT+=$'\n'"$(cat $U/status.json 2> /dev/null)"
  [[ $RC == 1 && "$(phase 2> /dev/null)" != "done" ]]; check "full disk ($m): no success of an earlier run" $?
done
finish
