#!/usr/bin/env bash
# test-upgrade.sh — tests the standalone upgrade scripts inside a throwaway
# container, with the real paths (/etc/clustereye, /etc/nginx, ...).
#
# Usage: bash scripts/test-upgrade.sh [base-image] [test ...]
#   bash scripts/test-upgrade.sh                        # ubuntu:24.04, every test file
#   bash scripts/test-upgrade.sh rockylinux:9           # RHEL family
#   bash scripts/test-upgrade.sh ubuntu:24.04 package   # only tests/package.sh
#
# Needs Docker, and internet access once to build the image. The tests run
# without a network. The image stays for the next run:
#   docker rmi ce-upgrade-test:<base>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="${1:-ubuntu:24.04}"
[[ $# -gt 0 ]] && shift

IMAGE="ce-upgrade-test:$(printf '%s' "$BASE" | tr -c 'A-Za-z0-9_.-' '-')"
NAME="ce-upgrade-test-$$-$(date +%s)"
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT TERM

docker build -q --build-arg "BASE=$BASE" -t "$IMAGE" "$ROOT/scripts/test-upgrade" >/dev/null
docker run --rm --init --name "$NAME" --network none -v "$ROOT:/repo:ro" \
  "$IMAGE" bash /repo/scripts/test-upgrade/run.sh "$@"
