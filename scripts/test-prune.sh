#!/usr/bin/env bash
# test-prune.sh — checks that prune-old-versions.sh keeps the API/UI pair of the
# newest customer release (updates/releases.json) besides the newest KEEP
# versions, and still works when that history is empty or missing.
# Runs on a temp copy of the scripts; the real downloads/ is never touched.
# Usage: bash scripts/test-prune.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
check() { if [[ "$2" == 0 ]]; then echo "PASS: $1"; else echo "FAIL: $1"; FAIL=1; fi; }

# fresh <dir>: a tree with api 1.6.80-83, ui 2.0.0-3, copies of the real agent
# releases.json and stable manifest (the copy is pruned, never the original).
fresh() {
  local t="$1"
  mkdir -p "$t/scripts" "$t/agents/stable" "$t/updates"
  cp "$ROOT"/scripts/{prune-old-versions.sh,write-latest.sh,generate-index.js} "$t/scripts/"
  for v in 1.6.80 1.6.81 1.6.82 1.6.83; do mkdir -p "$t/downloads/api/v$v"; done
  for v in 2.0.0 2.0.1 2.0.2 2.0.3; do mkdir -p "$t/downloads/ui/v$v"; done
  cp "$ROOT/releases.json" "$ROOT/agents/stable/manifest.json" "$t/" 2>/dev/null
  mv "$t/manifest.json" "$t/agents/stable/manifest.json"
}
prune() { ( cd "$1" && bash scripts/prune-old-versions.sh 2 >/dev/null 2>&1 ); }
has() { [[ -d "$1/downloads/$2" ]]; }

# 1) published pair kept beside the newest two
T="$TMP/a"; fresh "$T"
echo '[{"api_version":"1.6.80","ui_version":"2.0.0"}]' > "$T/updates/releases.json"
prune "$T"; rc=$?
[[ $rc == 0 ]]; check "prune exits 0 with a published release" $?
has "$T" api/v1.6.80 && has "$T" api/v1.6.82 && has "$T" api/v1.6.83 && ! has "$T" api/v1.6.81
check "api: 1.6.80, 1.6.82, 1.6.83 remain; 1.6.81 gone" $?
has "$T" ui/v2.0.0 && has "$T" ui/v2.0.2 && has "$T" ui/v2.0.3 && ! has "$T" ui/v2.0.1
check "ui: 2.0.0, 2.0.2, 2.0.3 remain; 2.0.1 gone" $?
[[ "$(cat "$T/downloads/api/LATEST")" == "1.6.83" ]]; check "api LATEST is the newest mirrored (1.6.83)" $?

# 2) empty history: only the newest two
T="$TMP/b"; fresh "$T"; echo '[]' > "$T/updates/releases.json"
prune "$T"
has "$T" api/v1.6.82 && has "$T" api/v1.6.83 && ! has "$T" api/v1.6.80 && ! has "$T" api/v1.6.81
check "empty history: api keeps only 1.6.82, 1.6.83" $?

# 3) releases.json missing
T="$TMP/c"; fresh "$T"; rm -rf "$T/updates"
prune "$T"; rc=$?
[[ $rc == 0 ]] && has "$T" api/v1.6.83 && ! has "$T" api/v1.6.80
check "missing releases.json: prunes to the newest two, exit 0" $?

# 4) a published pair that is also in the newest two is not doubled
T="$TMP/d"; fresh "$T"
echo '[{"api_version":"1.6.83","ui_version":"2.0.3"}]' > "$T/updates/releases.json"
prune "$T"
n=$(ls "$T/downloads/api" | grep -c '^v'); [[ $n == 2 ]]; check "pair inside newest two: 2 api dirs remain (got $n)" $?

exit $FAIL
