#!/usr/bin/env bash
# Create, time and delete workspaces: N rounds, alternating plain and
# sandbox. Times come from the Coder API (build created -> agent connected
# -> agent ready), plus wall clock from `coder create`.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cdr="coder"
n="${1:-5}"
out="$here/out/timing.jsonl"
tok="$(coder login token)"
api() { curl -sf -H "Coder-Session-Token: $tok" "http://localhost:3000/api/v2/$1"; }
for i in $(seq 1 "$n"); do
	for rt in ${RUNTIMES:-plain sandbox}; do
		ws="t-$rt-$i"
		nodes_before=$(kubectl get nodes --no-headers | wc -l)
		t0=$(date +%s.%N)
		"$cdr" create "$ws" -t ${TEMPLATE:-nitro} --parameter runtime=$rt --parameter devcontainer_demo=false -y >/dev/null 2>&1
		for _ in $(seq 1 240); do
			st=$("$cdr" list -o json 2>/dev/null | jq -r --arg w "$ws" '.[] | select(.name==$w) | [.latest_build.resources[]?.agents[]?.lifecycle_state] | join(",")')
			case "$st" in *ready*|*error*|*timeout*) break;; esac
			sleep 1
		done
		t1=$(date +%s.%N)
		id=$("$cdr" list -o json | jq -r --arg w "$ws" '.[] | select(.name==$w) | .id')
		api "workspaces/$id" | jq -c --arg rt "$rt" --arg i "$i" --argjson wall "$(python3 -c "print(round($t1-$t0,1))")" \
			--argjson nb "$nodes_before" --argjson na "$(kubectl get nodes --no-headers | wc -l)" '
			def ts: sub("\\.[0-9]+";"") | sub("Z$";"Z") | fromdateiso8601;
			.latest_build as $b | ($b.resources[].agents[]? | select(.name=="main")) as $a |
			{runtime:$rt, round:($i|tonumber), lifecycle:$a.lifecycle_state, wall_s:$wall,
			 build_s: (($b.job.completed_at|ts) - ($b.created_at|ts)),
			 connected_s: (($a.first_connected_at|ts) - ($b.created_at|ts)),
			 ready_s: (($a.ready_at|ts) - ($b.created_at|ts)),
			 nodes_before:$nb, nodes_after:$na}' | tee -a "$out"
		"$cdr" delete "$ws" -y >/dev/null 2>&1
		until [ -z "$(kubectl -n coder-workspaces get pods,pvc -o name 2>/dev/null)" ]; do sleep 2; done
	done
done
