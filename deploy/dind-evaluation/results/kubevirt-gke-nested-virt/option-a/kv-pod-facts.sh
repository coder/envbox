#!/usr/bin/env bash
# CORE-872 GKE-std: virsh domain XML and a PSS dry-run of a KubeVirt
# workspace's virt-launcher pod, taken from the first one Running in
# coder-workspaces (run next to the golden timing; read-only apart from the
# throwaway pss-* namespaces of pss-dryrun.sh). Output: kubevirt-a/out/.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/out"
export KUBECONFIG="$HOME/.kube/core-872-gke-std"
ns=coder-workspaces pod=""
for _ in $(seq 1 360); do
	pod=$(kubectl -n "$ns" get pods -l kubevirt.io=virt-launcher --field-selector status.phase=Running -o name 2>/dev/null | head -1)
	[ -n "$pod" ] && break
	sleep 5
done
[ -n "$pod" ] || { echo "no virt-launcher pod" >&2; exit 1; }
kubectl -n "$ns" exec "$pod" -c compute -- sh -c 'virsh list --name | head -1 | xargs -r virsh dumpxml' >"$out/virsh-domain.txt" 2>&1
kubectl -n "$ns" get "$pod" -o json | jq '{apiVersion, kind, metadata: {name: "virt-launcher-dryrun", namespace: "NS"}, spec: (.spec | del(.nodeName))}' |
	python3 -I -c 'import sys,json,yaml; print(yaml.safe_dump(json.load(sys.stdin)))' >"$out/virt-launcher-pod.yaml"
"$here/../option-a/pss-dryrun.sh" "$out/virt-launcher-pod.yaml" >"$out/pss-dryrun.txt" 2>&1
echo "facts from $pod"
