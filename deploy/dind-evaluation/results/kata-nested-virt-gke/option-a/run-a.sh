#!/usr/bin/env bash
# CORE-872 GKE Option A: run the dind evaluation suite in a privileged
# docker:dind pod for each runtime, one at a time (from ../../kata-nv/run-a.sh).
# Writes under OUTDIR/<label>/ (default ./out): the rendered pod, apply output
# (with any admission rejection verbatim), PSS dry-run, VM evidence, versions,
# suite log and the suite's results.
#
# Usage: run-a.sh [options] RUNTIME...
#   RUNTIME   a RuntimeClass (kata-qemu, kata-clh, kata-dragonball, kata-fc,
#             microvm), or none for a plain runc pod (label "plain")
#   -n K=V    nodeSelector entry, repeatable (std plain: -n workload=nested-virt)
#   -c CLASS  Autopilot ComputeClass (adds cloud.google.com/compute-class=CLASS)
#   -t T      toleration KEY=VALUE:EFFECT or KEY:EFFECT, repeatable. Kata and
#             microvm RuntimeClasses bring their own; this is for extra ones.
#   -o DIR    output root (default ./out)
#   -P        skip the PSS dry-run (pss-dryrun.sh)
# Needs KUBECONFIG (~/.kube/core-872-gke-std or -auto).
# Examples:
#   std:  run-a.sh kata-qemu kata-clh kata-dragonball kata-fc microvm
#         run-a.sh -n workload=nested-virt none
#   auto: run-a.sh -c microvm microvm;  run-a.sh -c n4 none
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
suite="$HOME/src/envbox/deploy/dind-evaluation/run-suite.sh"
kind_version=v0.33.0
devcontainer_cli_version=0.87.0
ns=dind-eval
outroot="$here/out"
pss=1
sel=() tol=()
while getopts "n:c:t:o:Ph" opt; do
	case "$opt" in
	n) sel+=("$OPTARG") ;;
	c) sel+=("cloud.google.com/compute-class=$OPTARG") ;;
	t) tol+=("$OPTARG") ;;
	o) outroot="$OPTARG" ;;
	P) pss=0 ;;
	*) sed -n '2,22p' "$0"; exit 2 ;;
	esac
done
shift $((OPTIND - 1))
[ $# -gt 0 ] || { sed -n '2,22p' "$0"; exit 2; }

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# render RUNTIME NAME: the template with names, runtimeClassName (dropped for
# none), nodeSelector and tolerations.
render() {
	sed -e "s/RUNTIME_CLASS/$1/g" -e "s/NAME/$2/g" "$here/suite-pod.tmpl.yaml" |
		python3 -I -c '
import sys, yaml
rc, sel, tol = sys.argv[1], sys.argv[2], sys.argv[3]
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d["kind"] != "Pod":
        continue
    s = d["spec"]
    if rc == "none":
        s.pop("runtimeClassName", None)
    if sel:
        s["nodeSelector"] = dict(kv.split("=", 1) for kv in sel.split(","))
    ts = []
    for t in filter(None, tol.split(",")):
        kv, effect = t.rsplit(":", 1)
        if "=" in kv:
            k, v = kv.split("=", 1)
            ts.append({"key": k, "operator": "Equal", "value": v, "effect": effect})
        else:
            ts.append({"key": kv, "operator": "Exists", "effect": effect})
    if ts:
        s["tolerations"] = ts
print(yaml.safe_dump_all(docs, sort_keys=False), end="")
' "$1" "$(IFS=,; echo "${sel[*]}")" "$(IFS=,; echo "${tol[*]}")"
}

for rc in "$@"; do
	label="$rc"
	[ "$rc" = none ] && label=plain
	out="$outroot/$label"
	mkdir -p "$out"
	log() { printf '%s [%s] %s\n' "$(date -u +%T)" "$label" "$*" | tee -a "$out/run.log"; }
	pod="dind-suite-$label"
	render "$rc" "$label" >"$out/suite-pod.yaml"

	if [ "$pss" = 1 ]; then
		"$here/pss-dryrun.sh" "$out/suite-pod.yaml" 2>&1 | tee "$out/pss-dryrun.txt"
	fi

	log "start pod"
	start=$(date +%s)
	if ! kubectl apply -n "$ns" -f "$out/suite-pod.yaml" >"$out/apply.txt" 2>&1; then
		log "apply rejected: $(tr '\n' ' ' <"$out/apply.txt")"
		kubectl delete -n "$ns" -f "$out/suite-pod.yaml" --ignore-not-found --wait=false >/dev/null 2>&1 || true
		continue
	fi
	if ! kubectl wait -n "$ns" "pod/$pod" --for=condition=Ready --timeout=600s; then
		kubectl describe pod -n "$ns" "$pod" >"$out/describe.txt" 2>&1
		kubectl logs -n "$ns" "$pod" --tail=100 >"$out/pod.log" 2>&1 || true
		log "pod not Ready, see describe.txt and pod.log"
		kubectl delete -n "$ns" -f "$out/suite-pod.yaml" --wait=false
		continue
	fi
	echo "pod_ready_seconds=$(($(date +%s) - start))" | tee "$out/timing.txt"

	ex() { kubectl exec -n "$ns" "$pod" -- "$@"; }
	node="$(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.spec.nodeName}')"
	{
		echo "runtime class: $rc"
		echo "pod runtimeClassName: $(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.spec.runtimeClassName}')"
		echo "node: $node ($(kubectl get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}'), $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.osImage}'), kernel $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kernelVersion}'), pool $(kubectl get node "$node" -o jsonpath='{.metadata.labels.cloud\.google\.com/gke-nodepool}'), sandbox $(kubectl get node "$node" -o jsonpath='{.metadata.labels.sandbox\.gke\.io/runtime}'))"
		# shellcheck disable=SC2016 # expands in the pod
		ex sh -c 'echo "guest kernel: $(uname -r)"; echo "guest dmi: $(cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name 2>/dev/null | tr "\n" " ")"; echo "guest uptime: $(cut -d" " -f1 /proc/uptime)s"; echo "guest block devices: $(ls /sys/block | tr "\n" " ")"; echo "guest cpus: $(nproc)"; grep MemTotal /proc/meminfo; (dmesg 2>/dev/null | grep -iE "hypervisor detected|DMI:|cloud.hypervisor|dragonball|firecracker" | head -3) || true'
	} | tee "$out/vm-evidence.txt"

	log "install suite dependencies"
	ex sh -c "apk add --no-cache bash curl python3 nodejs npm coreutils >/dev/null &&
		npm install -g @devcontainers/cli@$devcontainer_cli_version >/dev/null 2>&1 &&
		curl -fsSLo /usr/local/bin/kind https://kind.sigs.k8s.io/dl/$kind_version/kind-linux-amd64 &&
		chmod +x /usr/local/bin/kind &&
		docker version --format 'docker {{.Server.Version}}' && kind version && devcontainer --version" | tee "$out/versions.txt"

	log "run suite"
	kubectl cp "$suite" "$ns/$pod:/work/run-suite.sh"
	ex chmod +x /work/run-suite.sh
	set +e
	ex bash -c "cd /work && ./run-suite.sh -k -c -o /work/results/$label" 2>&1 | tee "$out/suite.log"
	set -e
	kubectl exec -n "$ns" "$pod" -- tar -C /work/results -cf - "$label" | tar -C "$outroot" -xf -
	log "done: $(grep -E 'checks passed' "$out/suite.log" | tail -1)"
	kubectl delete -n "$ns" -f "$out/suite-pod.yaml" --wait=true >/dev/null
done
