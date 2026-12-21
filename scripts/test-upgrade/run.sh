#!/usr/bin/env bash
# run.sh [test ...] — runs tests/<test>.sh (default: all) inside the container.
# Started by scripts/test-upgrade.sh; it changes /etc, /usr and /var freely.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[[ -f /.dockerenv ]] || { echo "run.sh only runs in the test container; use scripts/test-upgrade.sh" >&2; exit 2; }

tests=("$@")
if [[ ${#tests[@]} -eq 0 ]]; then
  for f in "$HERE"/tests/*.sh; do f=${f##*/}; tests+=("${f%.sh}"); done
fi

failed=()
for t in "${tests[@]}"; do
  echo "== $t"
  bash "$HERE/tests/$t.sh" || failed+=("$t")
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "FAILED: ${failed[*]}"
  exit 1
fi
echo "All test files passed: ${tests[*]}"
