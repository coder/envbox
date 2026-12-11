#!/usr/bin/env bash
# Creates the KubeVirt VM: root disk imported by CDI from the presigned S3
# URL, tools bundle fetched by cloud-init. Waits for the setup log.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
. "$here/out/urls.env"
key="$(cat "$here/vm-key.pub")"
o="$here/out/vm"; mkdir -p "$o"
python3 -I - "$here/k8s/kubevirt-vm.tmpl.yaml" "$o/vm.yaml" "$IMAGE_URL" "$TOOLS_URL" "$TOOLS_SHA256" "$key" <<'PY'
import sys
src, dst, img, tools, sha, key = sys.argv[1:]
t = open(src).read()
for a, b in (("IMAGE_URL", img), ("TOOLS_URL", tools), ("TOOLS_SHA256", sha), ("SSH_KEY", key)):
    t = t.replace(a, b)
open(dst, "w").write(t)
PY
chmod 600 "$o/vm.yaml"
date -u +"vm apply %T" | tee -a "$o/timeline.txt"
kubectl apply -n dind-eval -f "$o/vm.yaml"
