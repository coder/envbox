#!/usr/bin/env bash
# CORE-872 GKE-std: Option A for KubeVirt, the way the EKS run did it
# (results/kubevirt-eks-nested-virt: the suite as `coder` inside the VM over
# coder ssh, plus guest facts, the virt-launcher domain and a PSS dry-run of
# the virt-launcher pod). Here coder ssh runs from the workstation through the
# public LB instead of a toolbox pod. Workspace oa-golden from the
# kubevirt-golden template (defaults, no dev container demo), deleted after.
# The suite runs with TMPDIR=$HOME/tmp, as in level4.sh.
# Usage: run-a-golden.sh   Output: kubevirt-a/out/
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
g="$here/.."
out="$here/out"; mkdir -p "$out"
export KUBECONFIG="$HOME/.kube/core-872-gke-std"
suite="$HOME/src/envbox/deploy/dind-evaluation/run-suite.sh"
ws=oa-golden
c() { "$g/coder/cdr.sh" std "$@"; }
log() { echo "$(date -u +%FT%TZ) $*" | tee -a "$out/run.log"; }
log "create $ws"
t0=$(date +%s)
c create "$ws" -t kubevirt-golden --parameter devcontainer_demo=false --use-parameter-defaults -y >>"$out/create.log" 2>&1
s=""
for _ in $(seq 1 180); do
	s=$(c list -o json | jq -r ".[]|select(.name==\"$ws\")|.latest_build.resources[]?.agents[]?|select(.parent_id==null)|\"\(.status) \(.lifecycle_state)\"" | head -1)
	[ "$s" = "connected ready" ] && break
	sleep 5
done
log "agent $s after $(($(date +%s) - t0)) s"
echo "agent_ready_seconds=$(($(date +%s) - t0))" >"$out/timing.txt"
c ping "$ws" -n 5 >"$out/ping.txt" 2>&1
rsh() { c ssh "$ws" -- "$@"; }
rsh 'uname -r; . /etc/os-release; echo "$PRETTY_NAME"; docker version --format "docker {{.Server.Version}}"; docker compose version; docker buildx version; ls /dev/kvm 2>&1; cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name; systemd-detect-virt; nproc; grep MemTotal /proc/meminfo; df -h /; cat /root/golden-versions.txt 2>/dev/null || sudo cat /root/golden-versions.txt' >"$out/guest.txt" 2>&1
rsh 'mkdir -p ~/oa ~/tmp && cat > ~/oa/run-suite.sh && chmod +x ~/oa/run-suite.sh' <"$suite"
rsh 'command -v kind >/dev/null || { mkdir -p ~/.local/bin && curl -fsSLo ~/.local/bin/kind https://kind.sigs.k8s.io/dl/v0.33.0/kind-linux-amd64 && chmod +x ~/.local/bin/kind; }; export PATH=$HOME/.local/bin:$PATH; kind version; devcontainer --version' >"$out/versions.txt" 2>&1
log "run suite"
rsh 'export PATH=$HOME/.local/bin:$PATH; cd ~/oa && rm -rf results && TMPDIR=$HOME/tmp ./run-suite.sh -k -c -o ~/oa/results' >"$out/suite.log" 2>&1
rsh 'cat ~/oa/results/results.jsonl' >"$out/results.jsonl"
rsh 'cat ~/oa/results/security-shape.txt' >"$out/security-shape.txt"
log "suite: $(grep -E 'checks passed' "$out/suite.log" | tail -1)"
ns=coder-workspaces
pod=$(kubectl -n "$ns" get pods -l kubevirt.io=virt-launcher -o json | jq -r '.items[]|select(.metadata.name|test("oa-golden"))|.metadata.name' | head -1)
kubectl -n "$ns" exec "$pod" -c compute -- virsh dumpxml 1 >"$out/virsh-domain.txt" 2>&1 ||
	kubectl -n "$ns" exec "$pod" -c compute -- sh -c 'virsh list --all; virsh dumpxml $(virsh list --name | head -1)' >"$out/virsh-domain.txt" 2>&1
# PSS dry-run of the virt-launcher pod as KubeVirt created it.
kubectl -n "$ns" get pod "$pod" -o json | jq '{apiVersion, kind, metadata: {name: "virt-launcher-dryrun", namespace: "NS"}, spec: (.spec | del(.nodeName))}' |
	python3 -I -c 'import sys,json,yaml; print(yaml.safe_dump(json.load(sys.stdin)))' >"$out/virt-launcher-pod.yaml"
"$g/option-a/pss-dryrun.sh" "$out/virt-launcher-pod.yaml" >"$out/pss-dryrun.txt" 2>&1
c delete "$ws" -y >>"$out/create.log" 2>&1
log "done"
