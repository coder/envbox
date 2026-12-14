#!/usr/bin/env bash
# CORE-872 GKE Standard cluster (agent GKE-std, Tiers A to C). Usage:
#   up.sh STEP...    steps run in the order given; each one is idempotent
# Steps, in the usual order:
#   net ip nat cluster man pools freeze creds snap fcprep kata fcnode kubevirt
#   cdi storage coder golden netpol
# From ../level4/nv/up.sh (EKS): eksctl and launch templates become gcloud
# steps; the rest keeps the same shape. KUBECONFIG=~/.kube/core-872-gke-std.
set -euo pipefail
CLUSTER=core-872-gke-std KIND=std SUBNET_RANGE=10.20.0.0/20
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib.sh
source "$here/../lib.sh"
LOCATION="$ZONE"
LOGS="$here/logs"
m="$GKE_DIR/manifests"
kv="$GKE_DIR/../kubevirt/manifests"
mkdir -p "$LOGS"

step_net() { net_up; }
step_ip() { ip_up | tee "$here/nat-ip.txt"; }
step_nat() { nat_up; }

# Zonal Standard cluster, Regular channel, pinned version, private nodes,
# Dataplane V2 (NetworkPolicy for the microvm metadata block). The default
# pool is the system pool: e2-standard-4 x1. GKE has no flag to name it, so
# it stays "default-pool", labelled workload=system.
step_cluster() {
	if gcloud container clusters describe "$CLUSTER" --location "$LOCATION" >/dev/null 2>&1; then
		log "cluster $CLUSTER exists"; return 0
	fi
	date -u +%FT%TZ >"$LOGS/cluster-create-start.txt"
	gcloud container clusters create "$CLUSTER" --location "$LOCATION" \
		--release-channel regular --cluster-version "$GKE_VERSION" \
		--network "$NET" --subnetwork "$NET" --enable-ip-alias \
		--enable-private-nodes --enable-dataplane-v2 \
		--enable-master-authorized-networks --master-authorized-networks "$(workstation_cidr)" \
		--labels "$LABELS,cluster=$CLUSTER" \
		--machine-type e2-standard-4 --num-nodes 1 --disk-type pd-balanced --disk-size 100 \
		--node-labels workload=system 2>&1 | tee "$LOGS/cluster-create.log"
	date -u +%FT%TZ >"$LOGS/cluster-create-end.txt"
}

pool() { # NAME FLAGS...
	local name="$1"; shift
	if gcloud container node-pools describe "$name" --cluster "$CLUSTER" --location "$LOCATION" >/dev/null 2>&1; then
		log "node pool $name exists"; return 0
	fi
	log "node pool $name"
	gcloud container node-pools create "$name" --cluster "$CLUSTER" --location "$LOCATION" \
		--node-version "$GKE_VERSION" --labels "$LABELS,cluster=$CLUSTER" \
		--machine-type n4-standard-8 --disk-type hyperdisk-balanced "$@" 2>&1 | tee -a "$LOGS/pools-create.log"
}
# N4 takes Hyperdisk only, so boot disks are hyperdisk-balanced. Nested
# virtualization can only be set when a pool is created.
step_pools() {
	date -u +%FT%TZ >>"$LOGS/pools-create-start.txt"
	# Kata QEMU, Cloud Hypervisor, Dragonball, KubeVirt and plain pods.
	pool nv --num-nodes 3 --image-type UBUNTU_CONTAINERD --enable-nested-virtualization \
		--disk-size 100 --node-labels workload=nested-virt
	# Kata Firecracker: devmapper pool on a loop file on the boot disk
	# (60 GiB sparse, as on EKS), so a larger disk. Tainted from creation;
	# kata-fc-prep and kata-deploy tolerate it, and step fcnode lets the
	# kata-fc RuntimeClass tolerate it.
	pool kata-fc --num-nodes 1 --image-type UBUNTU_CONTAINERD --enable-nested-virtualization \
		--disk-size 200 --node-labels workload=kata-fc --node-taints workload=kata-fc:NoSchedule
	# GKE Sandbox microvm (Google-managed Kata with Cloud Hypervisor). The
	# image is GKE's default (COS); the docs allow COS or Ubuntu. GKE adds
	# the sandbox.gke.io/runtime=microvm label and NoSchedule taint.
	# gcloud 593 accepts type=microvm in GA although its help lists only
	# gvisor (SandboxTypeValidator has microvm as a hidden value).
	pool microvm --num-nodes 1 --sandbox type=microvm --enable-nested-virtualization \
		--disk-size 100 --node-labels workload=microvm
	date -u +%FT%TZ >>"$LOGS/pools-create-end.txt"
	gcloud container node-pools list --cluster "$CLUSTER" --location "$LOCATION" \
		--format='table(name,config.machineType,config.imageType,initialNodeCount,version,config.sandboxConfig.type,config.advancedMachineFeatures.enableNestedVirtualization)'
}

# No GKE upgrades for 3 days, so a node upgrade doesn't wipe kata-deploy's
# or kata-fc-prep's node changes mid-run.
step_freeze() {
	gcloud container clusters update "$CLUSTER" --location "$LOCATION" \
		--add-maintenance-exclusion-name core-872-runs \
		--add-maintenance-exclusion-start "$(date -u +%FT%TZ)" \
		--add-maintenance-exclusion-end "$(date -u -d '+3 days' +%FT%TZ)" \
		--add-maintenance-exclusion-scope no_upgrades || log "freeze failed (exclusion may exist already)"
}

# Private nodes turn on master authorized networks with an empty list, so
# kubectl from here times out on the public endpoint (found 2026-12-14).
# Allow this workstation's egress IP; rerun if that IP changes.
step_man() {
	gcloud container clusters update "$CLUSTER" --location "$LOCATION" \
		--enable-master-authorized-networks --master-authorized-networks "$(workstation_cidr)"
}

step_creds() { creds; }

# GKE ships the VolumeSnapshot CRDs and controller with the PD CSI driver.
step_snap() {
	kubectl get crd volumesnapshotclasses.snapshot.storage.k8s.io volumesnapshots.snapshot.storage.k8s.io
	sed "s#CLUSTER_NAME#$CLUSTER#" "$m/snapshot-class.yaml" | kubectl apply -f -
}

# Devmapper thin pool and containerd snapshotter config on the kata-fc node,
# before kata-deploy adds the fc runtime that uses it.
step_fcprep() {
	kubectl apply -f "$m/kata-fc-prep.yaml"
	kubectl -n kube-system rollout status ds/kata-fc-prep --timeout=10m
	kubectl -n kube-system logs ds/kata-fc-prep -c prep --tail=60 | tee "$LOGS/kata-fc-prep.log"
}

step_kata() {
	helm upgrade --install kata-deploy oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy --version 4.4.0 \
		-n kube-system -f "$m/kata-values.yaml" 2>&1 | tee "$LOGS/kata-install.log"
	for _ in $(seq 1 60); do
		[ "$(kubectl get nodes -l katacontainers.io/kata-runtime=true --no-headers 2>/dev/null | wc -l)" -ge 4 ] && break
		sleep 10
	done
	kubectl get nodes -L katacontainers.io/kata-runtime,workload,sandbox.gke.io/runtime
	kubectl get runtimeclass -o wide
}
# As on EKS: only the kata-fc RuntimeClass tolerates the kata-fc node's taint.
step_fcnode() {
	kubectl patch runtimeclass kata-fc --type merge \
		-p '{"scheduling":{"tolerations":[{"key":"workload","operator":"Equal","value":"kata-fc","effect":"NoSchedule"}]}}'
	kubectl get runtimeclass kata-fc -o jsonpath='{.scheduling}{"\n"}'
}

# Upstream KubeVirt v1.10.0 first. Its virt-operator Deployment requires a
# node labelled control-plane or master; GKE's control plane isn't a node,
# so expect it to stay Pending and fall back to the EKS-patched operator
# (only that affinity removed). The log records which one ran.
step_kubevirt() {
	kubectl apply --server-side -f "$kv/kubevirt-operator.yaml"
	if kubectl -n kubevirt rollout status deploy/virt-operator --timeout=180s; then
		log "kubevirt: upstream operator scheduled, no patch needed" | tee -a "$LOGS/kubevirt-operator.txt"
	else
		kubectl -n kubevirt get pods -o wide >>"$LOGS/kubevirt-operator.txt" 2>&1
		kubectl -n kubevirt describe pods -l kubevirt.io=virt-operator | sed -n '/Events:/,$p' >>"$LOGS/kubevirt-operator.txt" 2>&1
		log "kubevirt: upstream operator not scheduled in 180 s, applying the EKS patch (no control-plane affinity)" | tee -a "$LOGS/kubevirt-operator.txt"
		kubectl apply --server-side --force-conflicts -f "$kv/kubevirt-operator.core-872.yaml"
		kubectl -n kubevirt rollout status deploy/virt-operator --timeout=10m
	fi
	kubectl apply -f "$m/kubevirt-cr.core-872.yaml"
}
step_cdi() {
	kubectl apply -f "$kv/cdi-operator.yaml"
	kubectl apply -f "$m/cdi-cr.core-872.yaml"
	kubectl -n kubevirt wait kv kubevirt --for condition=Available --timeout=15m
	kubectl wait cdi cdi --for condition=Available --timeout=15m
}
# StorageClasses, and CDI clones of the golden image through CSI volume
# cloning (Hyperdisk Balanced supports same-zone disk clones; see
# manifests/README.md).
step_storage() {
	sed "s#CLUSTER_NAME#$CLUSTER#" "$m/storage-class-hyperdisk.yaml" | kubectl apply -f -
	sed "s#CLUSTER_NAME#$CLUSTER#" "$GKE_DIR/coder/deploy/storage-class.yaml" | kubectl apply -f -
	for _ in $(seq 1 30); do kubectl get storageprofile hyperdisk-balanced >/dev/null 2>&1 && break; sleep 5; done
	kubectl patch storageprofile hyperdisk-balanced --type merge -p '{"spec":{"cloneStrategy":"csi-clone"}}'
	kubectl get storageprofile hyperdisk-balanced -o jsonpath='{.spec}{"  "}{.status.cloneStrategy}{"\n"}'
}
step_coder() { coder_up '{"workload":"system"}'; }
step_golden() {
	kubectl apply -f "$m/golden.yaml" -f "$m/golden-rbac.yaml"
	date -u +%FT%TZ >"$LOGS/golden-start.txt"
	kubectl -n coder-images wait dv ubuntu-2404-docker --for condition=Ready --timeout=30m
	# The build VM powers itself off when cloud-init and the seal finish.
	for _ in $(seq 1 120); do
		case "$(kubectl -n coder-images get vm golden-build -o jsonpath='{.status.printableStatus}')" in Stopped | Succeeded) break ;; esac
		sleep 15
	done
	date -u +%FT%TZ >"$LOGS/golden-end.txt"
	kubectl -n coder-images get vm,vmi,dv,pvc
}
# Metadata server block for microvm pods (Google's GKE Sandbox docs).
step_netpol() {
	for ns in coder-workspaces dind-eval; do
		kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
		sed "s#NAMESPACE#$ns#" "$m/microvm-netpol.yaml" | kubectl apply -f -
	done
}

require_auth
for s in "$@"; do log "step $s"; "step_$s"; log "done $s"; done
