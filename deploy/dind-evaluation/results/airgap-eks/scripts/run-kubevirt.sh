#!/usr/bin/env bash
# The suite inside the KubeVirt VM, over virtctl ssh (API server port-forward).
# MODE is "mirror" or "prep", as in run-kata.sh. The VM keeps its Docker state
# between modes, so "prep" first removes every image and the build cache.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
export AWS_PROFILE=dind-eval AWS_REGION=us-east-2 KUBECONFIG="$here/kubeconfig"
mode="$1"
suite="$HOME/src/envbox/deploy/dind-evaluation/run-suite.sh"
reg="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.us-east-2.amazonaws.com"
out="$here/out/kubevirt-$mode"; mkdir -p "$out"
sshopts="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=15"
vssh() { "$here/bin/virtctl" ssh vmi/airgap-vm -n dind-eval --username ubuntu --identity-file "$here/vm-key" -t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null" -t "-o LogLevel=ERROR" -t "-o ServerAliveInterval=15" --command "$1"; }
vscp() { "$here/bin/virtctl" scp -n dind-eval --username ubuntu --identity-file "$here/vm-key" -t "-o StrictHostKeyChecking=no" -t "-o UserKnownHostsFile=/dev/null" -t "-o LogLevel=ERROR" -t "-o ServerAliveInterval=15" "$@"; }
vscp "$suite" vmi/airgap-vm:run-suite.sh
aws ecr get-login-password | vssh "docker login -u AWS --password-stdin $reg >/dev/null && echo logged-in"
env="ALPINE_IMAGE=$reg/docker.io/library/alpine:3.20 NGINX_IMAGE=$reg/docker.io/library/nginx:1.27-alpine DEVCONTAINER_FEATURE=$reg/ghcr.io/devcontainers/features/common-utils:2"
if [ "$mode" = prep ]; then
	vssh "docker system prune -af >/dev/null; docker buildx prune -af >/dev/null; rm -f /tmp/devcontainercli-ubuntu/control-manifest.json; docker pull -q $reg/docker.io/docker/dockerfile:1.4 && docker tag $reg/docker.io/docker/dockerfile:1.4 docker/dockerfile:1.4"
	env="ALPINE_IMAGE=$reg/core-872-airgap/alpine-apkmirror:3.20 NGINX_IMAGE=$reg/docker.io/library/nginx:1.27-alpine DEVCONTAINER_FEATURE=$reg/ghcr.io/devcontainers/features/common-utils:2 KIND_NODE_IMAGE=$reg/docker.io/kindest/node:v1.37.0"
fi
# prep-final: as in run-kata.sh.
if [ "$mode" = prep-final ]; then
	vssh "docker system prune -af >/dev/null; docker buildx prune -af >/dev/null; rm -f /tmp/devcontainercli-ubuntu/control-manifest.json; grep -q containers.dev /etc/hosts || echo '127.0.0.1 containers.dev' | sudo tee -a /etc/hosts >/dev/null"
	env="ALPINE_IMAGE=$reg/core-872-airgap/alpine-apkmirror:3.20 NGINX_IMAGE=$reg/docker.io/library/nginx:1.27-alpine DEVCONTAINER_FEATURE=$reg/ghcr.io/devcontainers/features/common-utils:2 KIND_NODE_IMAGE=$reg/docker.io/kindest/node:v1.37.0"
fi
vssh 'docker version --format "docker {{.Server.Version}}"; docker compose version; docker buildx version; kind version; devcontainer --version; node --version; echo "guest kernel: $(uname -r)"; systemd-detect-virt' | tee "$out/versions.txt"
vssh "chmod +x run-suite.sh && rm -rf results/kubevirt-$mode && nohup env $env bash -c './run-suite.sh -k -c -o results/kubevirt-$mode > suite-$mode.log 2>&1; echo exit \$? >> suite-$mode.log' >/dev/null 2>&1 & echo started"
for _ in $(seq 1 90); do
	sleep 10
	vssh "grep -q '^exit ' suite-$mode.log" 2>/dev/null && break
done
vssh "cat suite-$mode.log" | tee "$out/suite.log"
vssh "tar -C results -cf - kubevirt-$mode" | tar -C "$here/out" -xf - --transform "s#^kubevirt-$mode#kubevirt-$mode/results#"
