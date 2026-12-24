#!/usr/bin/env bash
# Server-side dry-run of a pod manifest in throwaway namespaces at each Pod
# Security level (copied from ../../userns/pss-dryrun.sh, used for the EKS runs).
# Usage: pss-dryrun.sh POD_MANIFEST (only the Pod document is applied).
set -uo pipefail
for lvl in restricted baseline privileged; do
	ns="pss-$lvl"
	kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	kubectl label namespace "$ns" --overwrite pod-security.kubernetes.io/enforce=$lvl >/dev/null
	printf '%s: ' "$lvl"
	python3 -c 'import sys,yaml; [print(yaml.safe_dump(d)) for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind")=="Pod"]' "$1" |
		sed "s/^  namespace: .*/  namespace: $ns/" |
		kubectl apply -n "$ns" --dry-run=server -f - 2>&1 | tr '\n' ' '
	echo
	kubectl delete namespace "$ns" --wait=false >/dev/null
done
