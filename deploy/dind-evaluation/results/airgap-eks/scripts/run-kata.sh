#!/usr/bin/env bash
# Option A on Kata QEMU in the air-gapped cluster. MODE is "mirror" (only the
# suite's mirror variables) or "prep" (also the air-gap preparation: kind
# node image from the mirror, the Dockerfile frontend pre-pulled and tagged,
# and an Alpine image that uses the in-cluster package mirror).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
mode="$1"
suite="$HOME/src/envbox/deploy/dind-evaluation/run-suite.sh"
reg="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-2.amazonaws.com"
ns=dind-eval pod=dind-suite-kata-qemu
out="$here/out/kata-$mode"; mkdir -p "$out"
sed "s#MIRROR#$reg#g" "$here/k8s/kata-suite-pod.tmpl.yaml" >"$out/suite-pod.yaml"
start=$(date +%s)
kubectl apply -n $ns -f "$out/suite-pod.yaml" >/dev/null
kubectl wait -n $ns pod/$pod --for=condition=Ready --timeout=600s
echo "pod_ready_seconds=$(($(date +%s) - start))" | tee "$out/timing.txt"
ex() { kubectl exec -n $ns $pod -- "$@"; }
aws ecr get-login-password | kubectl exec -i -n $ns $pod -- docker login -u AWS --password-stdin "$reg" >/dev/null
env=(ALPINE_IMAGE="$reg/docker.io/library/alpine:3.20" NGINX_IMAGE="$reg/docker.io/library/nginx:1.27-alpine"
	DEVCONTAINER_FEATURE="$reg/ghcr.io/devcontainers/features/common-utils:2")
if [ "$mode" = prep ]; then
	ex sh -c "docker pull -q $reg/docker.io/docker/dockerfile:1.4 && docker tag $reg/docker.io/docker/dockerfile:1.4 docker/dockerfile:1.4"
	env=(ALPINE_IMAGE="$reg/core-872-airgap/alpine-apkmirror:3.20" NGINX_IMAGE="$reg/docker.io/library/nginx:1.27-alpine"
		DEVCONTAINER_FEATURE="$reg/ghcr.io/devcontainers/features/common-utils:2"
		KIND_NODE_IMAGE="$reg/docker.io/kindest/node:v1.37.0")
fi
# prep-final: prep without the Dockerfile frontend pre-pull (the CLI omits the
# syntax line on Docker 23 and later), plus containers.dev pointed at
# 127.0.0.1 so the CLI's control manifest fetch fails at once instead of
# waiting for a TCP timeout.
if [ "$mode" = prep-final ]; then
	ex sh -c 'echo "127.0.0.1 containers.dev" >> /etc/hosts'
	env=(ALPINE_IMAGE="$reg/core-872-airgap/alpine-apkmirror:3.20" NGINX_IMAGE="$reg/docker.io/library/nginx:1.27-alpine"
		DEVCONTAINER_FEATURE="$reg/ghcr.io/devcontainers/features/common-utils:2"
		KIND_NODE_IMAGE="$reg/docker.io/kindest/node:v1.37.0")
fi
ex sh -c 'docker version --format "docker {{.Server.Version}}"; kind version; devcontainer --version; node --version; echo "guest kernel: $(uname -r)"' | tee "$out/versions.txt"
kubectl cp "$suite" "$ns/$pod:/work/run-suite.sh"
ex chmod +x /work/run-suite.sh
set +e
ex env "${env[@]}" bash -c "cd /work && ./run-suite.sh -k -c -o /work/results/kata-$mode" 2>&1 | tee "$out/suite.log"
set -e
ex tar -C /work/results -cf - "kata-$mode" | tar -C "$here/out" -xf - --transform "s#^kata-$mode#kata-$mode/results#"
kubectl delete -n $ns -f "$out/suite-pod.yaml" --wait=true >/dev/null
