#!/usr/bin/env bash
# Creates the launch template and the fully private cluster.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
lt="$(aws ec2 create-launch-template --launch-template-name core-872-airgap-nested-virt \
	--launch-template-data "file://$here/cluster/lt-nested-virt.json" \
	--tag-specifications 'ResourceType=launch-template,Tags=[{Key=project,Value=proj-dind-evaluation},{Key=ticket,Value=CORE-872}]' \
	--query LaunchTemplate.LaunchTemplateId --output text)"
echo "$lt" >"$here/out/lt-id.txt"
sed "s/LT_NESTED/$lt/" "$here/cluster/cluster.tmpl.yaml" >"$here/cluster/cluster.yaml"
date -u +%FT%TZ >"$here/out/cluster-create-start.txt"
eksctl create cluster -f "$here/cluster/cluster.yaml" --kubeconfig "$KUBECONFIG" 2>&1 | tee "$here/out/cluster-create.log"
date -u +%FT%TZ >"$here/out/cluster-create-end.txt"
