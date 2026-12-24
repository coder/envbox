#!/usr/bin/env bash
# Stop and start one existing workspace N times, timing each start. The home
# volume (and Envbox's inner image cache on it) persists between starts.
# Usage: restart.sh WORKSPACE RUNTIME [N]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/out/${OUT:-restart}.jsonl"
source "$here/lib.sh"
ws="$1"; rt="$2"; n="${3:-5}"
for i in $(seq 1 "$n"); do
	"$cdr" stop "$ws" -y >/dev/null 2>&1 || true
	until [ -z "$(kubectl -n coder-workspaces get pods -o name 2>/dev/null)" ]; do sleep 2; done
	t0=$(date +%s.%N)
	"$cdr" start "$ws" -y >/dev/null 2>&1 || true
	wait_ready "$ws"
	record "$ws" "$rt" "$i" "$(since "$t0")" restart
done
