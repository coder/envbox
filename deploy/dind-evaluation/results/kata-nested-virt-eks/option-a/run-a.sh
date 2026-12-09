#!/usr/bin/env bash
# CORE-872 Option A on Kata: run the dind evaluation suite in a privileged
# docker:dind pod for each Kata RuntimeClass, one at a time. Writes under
# ./out/<runtime class>/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
suite="$HOME/src/envbox/deploy/dind-evaluation/run-suite.sh"
kind_version=v0.33.0
devcontainer_cli_version=0.87.0
ns=dind-eval
classes=("$@")
[ ${#classes[@]} -gt 0 ] || classes=(kata-qemu kata-clh kata-dragonball)

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

for rc in "${classes[@]}"; do
	out="$here/out/$rc"
	mkdir -p "$out"
	log() { printf '%s [%s] %s\n' "$(date -u +%T)" "$rc" "$*" | tee -a "$out/run.log"; }
	pod="dind-suite-$rc"
	sed "s/RUNTIME_CLASS/$rc/g" "$here/suite-pod.tmpl.yaml" >"$out/suite-pod.yaml"

	log "start pod"
	start=$(date +%s)
	kubectl apply -n "$ns" -f "$out/suite-pod.yaml" >/dev/null
	if ! kubectl wait -n "$ns" "pod/$pod" --for=condition=Ready --timeout=600s; then
		kubectl describe pod -n "$ns" "$pod" >"$out/describe.txt"
		log "pod not Ready, see describe.txt"
		kubectl delete -n "$ns" -f "$out/suite-pod.yaml" --wait=false
		continue
	fi
	echo "pod_ready_seconds=$(($(date +%s) - start))" | tee "$out/timing.txt"

	ex() { kubectl exec -n "$ns" "$pod" -- "$@"; }
	node="$(kubectl get pod -n "$ns" "$pod" -o jsonpath='{.spec.nodeName}')"
	{
		echo "runtime class: $rc"
		echo "node: $node ($(kubectl get node "$node" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}'), $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.osImage}'), kernel $(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kernelVersion}'))"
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
	ex bash -c "cd /work && ./run-suite.sh -k -c -o /work/results/$rc" 2>&1 | tee "$out/suite.log"
	set -e
	kubectl exec -n "$ns" "$pod" -- tar -C /work/results -cf - "$rc" | tar -C "$here/out" -xf -
	log "done: $(grep -E 'checks passed' "$out/suite.log" | tail -1)"
	kubectl delete -n "$ns" -f "$out/suite-pod.yaml" --wait=true >/dev/null
done
