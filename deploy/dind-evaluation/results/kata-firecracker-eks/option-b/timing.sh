#!/usr/bin/env bash
# Create, time and delete workspaces: N rounds, alternating runtimes. Each
# runtime has its own template (TEMPLATE_<runtime>, default the runtime name)
# and parameters (PARAMS_<runtime>). Times come from the Coder API (build
# created -> agent connected -> agent ready), plus wall clock from
# `coder create`. Each create gets a new home volume, so it's a cold start.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
n="${1:-5}"
out="$here/out/${OUT:-timing}.jsonl"
source "$here/lib.sh"
for i in $(seq 1 "$n"); do
	for rt in ${RUNTIMES:-plain envbox}; do
		ws="t-${rt//_/-}-$i"
		tv="TEMPLATE_$rt"; pv="PARAMS_$rt"
		params=()
		for p in ${!pv:-}; do params+=(--parameter "$p"); done
		t0=$(date +%s.%N)
		"$cdr" create "$ws" -t "${!tv:-$rt}" "${params[@]}" -y >/dev/null 2>&1 || true
		wait_ready "$ws"
		record "$ws" "$rt" "$i" "$(since "$t0")" create
		"$cdr" delete "$ws" -y >/dev/null 2>&1 || true
		until [ -z "$(kubectl -n coder-workspaces get pods,pvc -o name 2>/dev/null)" ]; do sleep 2; done
	done
done
