# Shared helpers for timing.sh and restart.sh. Expects $here and $out.
cdr="$here/cdr.sh"
tok="$(cat "$here/.coder-config/session")"
api() { curl -sf -H "Coder-Session-Token: $tok" "http://localhost:3000/api/v2/$1"; }
wait_ready() {
	for _ in $(seq 1 600); do
		st=$("$cdr" list -o json 2>/dev/null | jq -r --arg w "$1" '.[] | select(.name==$w) | [.latest_build.resources[]?.agents[]?.lifecycle_state] | join(",")')
		case "$st" in *ready*|*error*|*timeout*) return;; esac
		sleep 1
	done
}
record() { # workspace runtime round wall mode
	id=$("$cdr" list -o json | jq -r --arg w "$1" '.[] | select(.name==$w) | .id')
	api "workspaces/$id" | jq -c --arg rt "$2" --arg i "$3" --argjson wall "$4" --arg mode "$5" \
		--argjson na "$(kubectl get nodes --no-headers | wc -l)" '
		def ts: sub("\\.[0-9]+";"") | sub("Z$";"Z") | fromdateiso8601;
		.latest_build as $b | ($b.resources[].agents[]? | select(.name=="main")) as $a |
		{runtime:$rt, mode:$mode, round:($i|tonumber), lifecycle:$a.lifecycle_state, wall_s:$wall,
		 build_s: (($b.job.completed_at|ts) - ($b.created_at|ts)),
		 connected_s: (($a.first_connected_at|ts) - ($b.created_at|ts)),
		 ready_s: (($a.ready_at|ts) - ($b.created_at|ts)),
		 nodes:$na}' | tee -a "$out"
}
since() { python3 -c "import time; print(round(time.time()-$1,1))"; }
