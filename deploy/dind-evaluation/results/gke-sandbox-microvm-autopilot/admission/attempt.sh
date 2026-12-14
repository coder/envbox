#!/usr/bin/env bash
# CORE-872 GKE-auto admission probe. Usage:
#   attempt.sh NAME RUNTIME CLASS SECCTX_JSON [POD_SECCTX_JSON] [ANNOTATIONS_JSON]
# RUNTIME microvm or none; CLASS a ComputeClass (microvm, n4) or none.
# Renders a docker:dind pod (dockerd on an emptyDir /var/lib/docker), saves
# Env: CPU, MEM, EXTRA_SPEC (JSON merged into the pod spec), IMAGE, CMD (after the probe prints), DATA (emptyDir mount path), WAIT, KEEP.
# NAME/pod.yaml, the server dry-run and the real apply responses verbatim,
# and, if admitted, the pod status, events, dockerd log, uname -r and DMI.
set -uo pipefail
name="$1" rt="$2" cls="$3" sc="$4" psc="${5:-{\}}" ann="${6:-{\}}"
here="$(cd "$(dirname "$0")" && pwd)"
export KUBECONFIG="$HOME/.kube/core-872-gke-auto"
ns=dind-eval out="$here/$name" pod="adm-$name"
mkdir -p "$out"
python3 -I - "$pod" "$rt" "$cls" "$sc" "$psc" "$ann" >"$out/pod.yaml" <<'PY'
import json, os, sys, yaml
pod, rt, cls, sc, psc, ann = sys.argv[1:]
spec = {
    "automountServiceAccountToken": False,
    "terminationGracePeriodSeconds": 0,
    "containers": [{
        "name": "dind",
        "image": os.environ.get("IMAGE", "public.ecr.aws/docker/library/docker:29.9.2-dind"),
        "command": ["sh", "-c", "uname -r; cat /sys/class/dmi/id/product_name 2>&1; id; grep -E 'Cap|Seccomp|NoNewPrivs' /proc/self/status; cat /proc/self/attr/current 2>&1; " + os.environ.get("CMD", "exec dockerd-entrypoint.sh dockerd --host=unix:///var/run/docker.sock")],
        "securityContext": json.loads(sc),
        "volumeMounts": [{"name": "docker", "mountPath": os.environ.get("DATA", "/var/lib/docker")}],
        "resources": {"requests": {"cpu": os.environ.get("CPU", "1"), "memory": os.environ.get("MEM", "2Gi")}, "limits": {"cpu": os.environ.get("CPU", "1"), "memory": os.environ.get("MEM", "2Gi")}},
    }],
    "volumes": [{"name": "docker", "emptyDir": {}}],
}
if json.loads(psc):
    spec["securityContext"] = json.loads(psc)
spec.update(json.loads(os.environ.get("EXTRA_SPEC", "{}")))
if rt != "none":
    spec["runtimeClassName"] = rt
if cls != "none":
    spec["nodeSelector"] = {"cloud.google.com/compute-class": cls}
meta = {"name": pod, "namespace": "dind-eval", "labels": {"app": "adm-probe"}}
if json.loads(ann):
    meta["annotations"] = json.loads(ann)
print(yaml.safe_dump({"apiVersion": "v1", "kind": "Pod", "metadata": meta, "spec": spec}, sort_keys=False), end="")
PY
{ echo "\$ kubectl apply --dry-run=server -f pod.yaml   ($(date -u +%FT%TZ))"; kubectl apply --dry-run=server -f "$out/pod.yaml" 2>&1; echo "exit $?"; } >"$out/dryrun.txt"
{ echo "\$ kubectl apply -f pod.yaml   ($(date -u +%FT%TZ))"; kubectl apply -f "$out/pod.yaml" 2>&1; echo "exit $?"; } >"$out/apply.txt"
cat "$out/dryrun.txt" "$out/apply.txt"
if grep -q '^exit 0' "$out/apply.txt"; then
	kubectl -n $ns get pod "$pod" -o yaml >"$out/admitted-pod.yaml" 2>&1
	kubectl -n $ns wait pod "$pod" --for=condition=Ready --timeout="${WAIT:-600}s" >/dev/null 2>&1
	sleep 15
	kubectl -n $ns get pod "$pod" -o wide >"$out/status.txt" 2>&1
	kubectl -n $ns describe pod "$pod" >"$out/describe.txt" 2>&1
	kubectl -n $ns logs "$pod" --tail=200 >"$out/pod.log" 2>&1
	{ kubectl -n $ns exec "$pod" -- sh -c 'echo "uname -r: $(uname -r)"; echo "product_name: $(cat /sys/class/dmi/id/product_name 2>&1)"; echo "sys_vendor: $(cat /sys/class/dmi/id/sys_vendor 2>&1)"; docker info --format "docker {{.ServerVersion}} driver {{.Driver}}" 2>&1; docker run --rm public.ecr.aws/docker/library/alpine:3.20 echo docker-run-ok 2>&1 | tail -3'; } >"$out/exec.txt" 2>&1
	node=$(kubectl -n $ns get pod "$pod" -o jsonpath='{.spec.nodeName}')
	[ -n "$node" ] && kubectl get node "$node" -o jsonpath='node kernel {.status.nodeInfo.kernelVersion} os {.status.nodeInfo.osImage} type {.metadata.labels.node\.kubernetes\.io/instance-type} sandbox {.metadata.labels.sandbox\.gke\.io/runtime}{"\n"}' >>"$out/exec.txt"
	tail -n +1 "$out/status.txt" "$out/exec.txt"
	[ "${KEEP:-0}" = 1 ] || kubectl -n $ns delete pod "$pod" --wait=false >/dev/null 2>&1
fi
