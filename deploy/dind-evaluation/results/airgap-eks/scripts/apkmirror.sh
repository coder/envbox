#!/usr/bin/env bash
# Starts the in-cluster partial Alpine mirror and copies the packages in.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
reg="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-2.amazonaws.com"
sed "s#MIRROR#$reg#g" "$here/k8s/apk-mirror.tmpl.yaml" | kubectl apply -n dind-eval -f -
kubectl wait -n dind-eval pod/apk-mirror --for=condition=Ready --timeout=300s
tar -C "$here/dl/apk-mirror" -cf - v3.20 | kubectl exec -i -n dind-eval apk-mirror -- tar -C /usr/share/nginx/html -xf -
kubectl exec -n dind-eval apk-mirror -- sh -c 'ls /usr/share/nginx/html/v3.20/main/x86_64 | wc -l'
