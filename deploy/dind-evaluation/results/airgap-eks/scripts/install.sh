#!/usr/bin/env bash
# Installs kata-deploy (Helm chart from the mirror), KubeVirt and CDI with
# every image pointed at the private mirror.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
reg="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-2.amazonaws.com"
o="$here/out/install"; mkdir -p "$o"
kubectl apply -f "$here/k8s/storage-class.yaml"
kubectl create namespace dind-eval --dry-run=client -o yaml | kubectl apply -f -
# kata-deploy: chart pulled from the mirror as an OCI artifact.
aws ecr get-login-password | helm registry login "$reg" -u AWS --password-stdin
sed "s#MIRROR#$reg#g" "$here/cluster/kata-values.tmpl.yaml" >"$o/kata-values.yaml"
# Pin kubectl (upstream values say "latest") by the mirrored digest: the
# chart uses a reference that contains "@" as is.
kd="$(awk -F'\t' '$1=="quay.io/kata-containers/kubectl:latest"{print $5}' "$here/out/images.tsv")"
[ -n "$kd" ]
python3 -I - "$o/kata-values.yaml" "$reg/quay.io/kata-containers/kubectl@$kd" <<'PY'
import sys, yaml
p, ref = sys.argv[1:]
v = yaml.safe_load(open(p))
v["kubectlImage"] = {"reference": ref, "tag": ""}
yaml.safe_dump(v, open(p, "w"), sort_keys=False)
PY
date -u +"kata start %T" | tee -a "$o/timeline.txt"
helm install kata-deploy "oci://$reg/ghcr.io/kata-containers/kata-deploy-charts/kata-deploy" --version 4.4.0 \
	-n kube-system -f "$o/kata-values.yaml" --wait --timeout 15m 2>&1 | tee "$o/kata-install.log"
date -u +"kata done %T" | tee -a "$o/timeline.txt"
# KubeVirt: operator image and VIRT_OPERATOR_IMAGE point at the mirror; the
# CR sets no imageRegistry, so the operator derives it from its own image.
sed "s#quay.io/kubevirt/#$reg/quay.io/kubevirt/#g" "$here/../kubevirt/manifests/kubevirt-operator.yaml" |
	python3 "$here/scripts/patch-operator.py" >"$o/kubevirt-operator.airgap.yaml"
kubectl apply --server-side -f "$o/kubevirt-operator.airgap.yaml" >/dev/null
kubectl apply -f "$here/k8s/kubevirt-cr.core-872.yaml"
# CDI: the CR has no registry field; the operator's image env vars do it.
sed "s#quay.io/kubevirt/#$reg/quay.io/kubevirt/#g" "$here/../kubevirt/manifests/cdi-operator.yaml" >"$o/cdi-operator.airgap.yaml"
kubectl apply -f "$o/cdi-operator.airgap.yaml" >/dev/null
kubectl apply -f "$here/k8s/cdi-cr.core-872.yaml"
date -u +"kubevirt+cdi applied %T" | tee -a "$o/timeline.txt"
kubectl wait -n kubevirt kv/kubevirt --for=condition=Available --timeout=15m
kubectl wait cdi/cdi --for=condition=Available --timeout=15m
date -u +"kubevirt+cdi available %T" | tee -a "$o/timeline.txt"
kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{range .spec.containers[*]}{.image}{" "}{end}{range .spec.initContainers[*]}{.image}{" "}{end}{"\n"}{end}' >"$o/pod-images.tsv"
