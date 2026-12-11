#!/usr/bin/env bash
# Runs the Docker-in-workspace evaluation suite from inside a workspace and
# records the result of each check, its duration, and the security shape of
# the environment. Every candidate runtime (Envbox, Sysbox, Kata, KubeVirt,
# rootless Podman, and so on) runs the same suite so results are comparable.
#
# Usage: run-suite.sh [-o OUTPUT_DIR] [-l MAX_LEVEL] [-k] [-c]
#   -o  directory for results (default: ./results/<hostname>-<timestamp>)
#   -l  highest use-case level to run, 1 to 3 (default: 3)
#   -k  also create a kind cluster in level 3 (slow, pulls a large image)
#   -c  keep running later levels after a level fails
#
# Level 3 also runs dev container checks when the devcontainer CLI
# (@devcontainers/cli) is on PATH, and skips them otherwise.
#
# Environment:
#   ENGINE                container CLI to test (default: docker; podman works)
#   ALPINE_IMAGE          image for small checks (default: alpine:3.20)
#   NGINX_IMAGE           image for network checks (default: nginx:1.27-alpine)
#   DEVCONTAINER_FEATURE  Feature for the dev container build check
#                         (default: ghcr.io/devcontainers/features/common-utils:2)
#   Point the image and Feature variables at a mirror to run in an air-gapped
#   cluster.

set -uo pipefail

ENGINE="${ENGINE:-docker}"
ALPINE_IMAGE="${ALPINE_IMAGE:-alpine:3.20}"
NGINX_IMAGE="${NGINX_IMAGE:-nginx:1.27-alpine}"
DEVCONTAINER_FEATURE="${DEVCONTAINER_FEATURE:-ghcr.io/devcontainers/features/common-utils:2}"
MAX_LEVEL=3
RUN_KIND=0
CONTINUE=0
OUT=""

while getopts "o:l:kch" opt; do
	case "$opt" in
	o) OUT="$OPTARG" ;;
	l) MAX_LEVEL="$OPTARG" ;;
	k) RUN_KIND=1 ;;
	c) CONTINUE=1 ;;
	*)
		sed -n '2,24p' "$0"
		exit 2
		;;
	esac
done

OUT="${OUT:-./results/$(hostname)-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$OUT"
RESULTS="$OUT/results.jsonl"
: >"$RESULTS"

# Unique names so concurrent runs on one daemon don't collide.
ID="dindeval-$$-$RANDOM"
WORK="$(mktemp -d)"
FAILED_LEVELS=()

# Dev container checks tag their containers with this label, and build images
# named vsc-<folder>-..., where every folder starts with $ID.
DC_LABEL="dindeval.id=$ID"
cleanup_devcontainers() {
	command -v devcontainer >/dev/null || return 0
	"$ENGINE" ps -aq --filter "label=$DC_LABEL" | xargs -r "$ENGINE" rm -f -v >/dev/null 2>&1
	if [ -f "$WORK/$ID-dc-compose/.devcontainer/compose.yaml" ]; then
		"$ENGINE" compose -p "$ID-dc-compose" -f "$WORK/$ID-dc-compose/.devcontainer/compose.yaml" \
			down -v >/dev/null 2>&1
	fi
	"$ENGINE" images -q --filter "reference=vsc-$ID-*" | sort -u | xargs -r "$ENGINE" rmi -f >/dev/null 2>&1
	# Podman keeps the untagged Feature build stage as a dangling image, so
	# remove dangling images that appeared during the checks.
	if [ -n "${DC_DANGLING_BEFORE+set}" ]; then
		"$ENGINE" images -q --no-trunc --filter dangling=true | sort -u |
			comm -13 <(printf '%s\n' "$DC_DANGLING_BEFORE") - | xargs -r "$ENGINE" rmi -f >/dev/null 2>&1
	fi
	return 0
}

cleanup() {
	"$ENGINE" rm -f "$ID-web" "$ID-vol" >/dev/null 2>&1
	"$ENGINE" volume rm -f "$ID-data" >/dev/null 2>&1
	"$ENGINE" rmi -f "$ID-build:1" "$ID-multi:1" >/dev/null 2>&1
	if [ -f "$WORK/compose.yaml" ]; then
		(cd "$WORK" && "$ENGINE" compose -p "$ID" down -v >/dev/null 2>&1)
	fi
	cleanup_devcontainers
	if [ "$RUN_KIND" = 1 ] && command -v kind >/dev/null; then
		kind delete cluster --name "$ID" >/dev/null 2>&1
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT

# Monotonic milliseconds from /proc/uptime (10 ms resolution). Wall-clock time
# can step backwards when the clock is adjusted mid-run.
now_ms() { awk '{ printf "%d", $1 * 1000 }' /proc/uptime; }

json_escape() {
	python3 -I -c 'import json,sys; print(json.dumps(sys.stdin.read().strip()))'
}

# check LEVEL NAME COMMAND...: runs COMMAND, records pass or fail and the
# duration, and keeps the last lines of output for failures.
check() {
	local level="$1" name="$2"
	shift 2
	local start end status secs detail
	start="$(now_ms)"
	if detail="$("$@" 2>&1)"; then status=pass; else status=fail; fi
	end="$(now_ms)"
	secs="$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.2f", (e - s) / 1000 }')"
	if [ "$status" = fail ]; then
		FAILED_LEVELS+=("$level")
	else
		detail=""
	fi
	printf '{"level":%s,"check":"%s","status":"%s","seconds":%s,"detail":%s}\n' \
		"$level" "$name" "$status" "$secs" "$(printf '%s' "$detail" | tail -n 5 | json_escape)" >>"$RESULTS"
	printf '  %-4s %7ss  %s\n' "$status" "$secs" "$name"
}

level_failed() {
	local l
	[ "$CONTINUE" = 1 ] && return 1
	for l in "${FAILED_LEVELS[@]:-}"; do
		[ "$l" = "$1" ] && return 0
	done
	return 1
}

# The security shape is recorded as seen from inside the workspace. The node
# side (privileged pods, runtime installs, operators) must be written up
# separately in the findings because it is not visible from here.
record_security_shape() {
	local f="$OUT/security-shape.txt"
	{
		echo "## identity"
		echo "uid=$(id -u) gid=$(id -g) user=$(id -un)"
		if sudo -n true 2>/dev/null; then
			echo "passwordless sudo: yes"
			echo "root capabilities via sudo: $(sudo -n grep CapEff /proc/self/status)"
		else
			echo "passwordless sudo: no"
		fi
		echo "## process status"
		grep -E '^(CapInh|CapPrm|CapEff|CapBnd|CapAmb|NoNewPrivs|Seccomp|Seccomp_filters):' /proc/self/status
		echo "## user namespace (identity map means none)"
		cat /proc/self/uid_map
		echo "## kernel and virtualization"
		uname -srm
		systemd-detect-virt 2>/dev/null || echo "systemd-detect-virt: unavailable"
		echo "## cgroups"
		stat -fc 'cgroupfs type: %T' /sys/fs/cgroup
		if [ -w /sys/fs/cgroup ]; then echo "/sys/fs/cgroup writable"; else echo "/sys/fs/cgroup read-only"; fi
		echo "## devices"
		for d in /dev/kvm /dev/fuse /dev/net/tun /dev/kmsg; do
			if [ -e "$d" ]; then echo "$d present"; else echo "$d absent"; fi
		done
		echo "## engine"
		"$ENGINE" version 2>&1 | sed -n '1,40p'
		"$ENGINE" info 2>&1 | grep -iE 'rootless|security|seccomp|cgroup|runtime|storage driver|userns|server version'
	} >"$f" 2>&1
}

# Not scored: records whether the suite ran in a Coder workspace, from the
# variables the Coder agent sets in its sessions. Summaries count only rows
# with a "check" field.
record_workspace_context() {
	python3 -I -c '
import json, os, sys
print(json.dumps({"record": "workspace-context",
                  "coder": os.environ.get("CODER", ""),
                  "template": os.environ.get("CODER_WORKSPACE_TEMPLATE_NAME", ""),
                  "agent": os.environ.get("CODER_WORKSPACE_AGENT_NAME", "")}))
' >>"$RESULTS"
}

echo "Results: $OUT"
echo "Engine:  $ENGINE"
record_workspace_context
record_security_shape

# Level 1: docker commands at runtime.
echo "Level 1: docker commands"
check 1 engine-reachable "$ENGINE" info
check 1 pull-image "$ENGINE" pull -q "$ALPINE_IMAGE"
check 1 run-container "$ENGINE" run --rm "$ALPINE_IMAGE" true
check 1 outbound-network "$ENGINE" run --rm "$ALPINE_IMAGE" wget -q -O /dev/null -T 10 http://example.com
check 1 run-detached "$ENGINE" run -d --name "$ID-web" -p 127.0.0.1::80 "$NGINX_IMAGE"
check 1 exec-into-container "$ENGINE" exec "$ID-web" nginx -v
publish_reachable() {
	local port
	port="$("$ENGINE" port "$ID-web" 80/tcp | head -n1 | sed 's/.*://')"
	for _ in $(seq 1 20); do
		curl -sf -o /dev/null "http://127.0.0.1:$port" && return 0
		sleep 0.5
	done
	return 1
}
check 1 published-port "publish_reachable"
volume_persists() {
	"$ENGINE" run --rm -v "$ID-data:/data" "$ALPINE_IMAGE" sh -c 'echo ok > /data/f' &&
		"$ENGINE" run --rm -v "$ID-data:/data" "$ALPINE_IMAGE" grep -q ok /data/f
}
check 1 named-volume-persists "volume_persists"
# Accepting the flags is not enough: some setups (for example Podman with
# cgroups disabled) ignore them. Check the limit is applied in the container's
# own cgroup.
memory_limit_enforced() {
	local got
	got="$("$ENGINE" run --rm --memory 32m "$ALPINE_IMAGE" sh -c \
		'cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes')"
	echo "memory limit seen in container: $got (want 33554432)"
	[ "$got" = 33554432 ]
}
check 1 memory-limit-enforced "memory_limit_enforced"
cpu_limit_enforced() {
	local got
	got="$("$ENGINE" run --rm --cpus 0.5 "$ALPINE_IMAGE" sh -c \
		'cat /sys/fs/cgroup/cpu.max 2>/dev/null || cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us')"
	echo "cpu limit seen in container: $got (want a 50% quota)"
	case "$got" in
	"50000 100000" | 50000) return 0 ;;
	*) return 1 ;;
	esac
}
check 1 cpu-limit-enforced "cpu_limit_enforced"
# A nested container that shares the workspace network namespace has no
# network isolation, and published ports are not really being published.
network_isolated() {
	local ws inner
	ws="$(readlink /proc/self/ns/net)"
	inner="$("$ENGINE" run --rm "$ALPINE_IMAGE" readlink /proc/self/ns/net)"
	echo "workspace netns $ws, container netns $inner"
	[ -n "$inner" ] && [ "$ws" != "$inner" ]
}
check 1 network-namespace-isolated "network_isolated"

if [ "$MAX_LEVEL" -ge 2 ] && ! level_failed 1; then
	echo "Level 2: image builds"
	printf 'FROM %s\nRUN echo built > /built\n' "$ALPINE_IMAGE" >"$WORK/Dockerfile"
	check 2 build-image "$ENGINE" build -q -t "$ID-build:1" "$WORK"
	printf 'FROM %s AS a\nRUN echo stage > /s\nFROM %s\nCOPY --from=a /s /s\n' "$ALPINE_IMAGE" "$ALPINE_IMAGE" >"$WORK/Dockerfile.multi"
	check 2 multi-stage-build "$ENGINE" build -q -f "$WORK/Dockerfile.multi" -t "$ID-multi:1" "$WORK"
	check 2 run-built-image "$ENGINE" run --rm "$ID-multi:1" cat /s
	if [ "$ENGINE" = docker ]; then
		check 2 buildx-available docker buildx version
	fi
fi

if [ "$MAX_LEVEL" -ge 3 ] && ! level_failed 1 && ! level_failed 2; then
	echo "Level 3: Compose and nested tools"
	cat >"$WORK/compose.yaml" <<EOF
services:
  client:
    image: $ALPINE_IMAGE
    command: sh -c "for i in 1 2 3 4 5 6 7 8 9 10; do wget -q -O /dev/null http://web && exit 0; sleep 1; done; exit 1"
    depends_on: [web]
  web:
    image: $NGINX_IMAGE
EOF
	compose_networking() {
		(cd "$WORK" && "$ENGINE" compose -p "$ID" up --abort-on-container-exit --exit-code-from client)
	}
	check 3 compose-service-networking "compose_networking"
	if command -v devcontainer >/dev/null; then
		# Each config gets its own folder under $WORK, named after $ID, so
		# image and Compose project names are unique per run. The CLI finds an
		# existing container by its id labels, so each config needs its own.
		# The user data folder keeps the Feature cache and generated files in
		# $WORK.
		dc() {
			local sub="$1" name="$2" dir="$WORK/$ID-$2"
			shift 2
			local args=(--workspace-folder "$dir" --user-data-folder "$WORK/devcontainer-data" --id-label "$DC_LABEL" --id-label "dindeval.config=$name")
			[ "$ENGINE" = docker ] || args+=(--docker-path "$ENGINE")
			# Drop Node stack traces so the failure detail keeps the error.
			devcontainer "$sub" "${args[@]}" "$@" 2>&1 | grep -v -e '^    at ' -e '^$'
			return "${PIPESTATUS[0]}"
		}
		dc_config() {
			mkdir -p "$WORK/$ID-$1/.devcontainer"
			cat >"$WORK/$ID-$1/.devcontainer/devcontainer.json"
		}
		DC_DANGLING_BEFORE="$("$ENGINE" images -q --no-trunc --filter dangling=true | sort -u)"
		dc_config dc-image <<EOF
{ "image": "$ALPINE_IMAGE" }
EOF
		dc_up_image() {
			dc up dc-image && dc exec dc-image cat /etc/os-release
		}
		check 3 devcontainer-up-image "dc_up_image"
		# Any Feature makes the CLI build a derived image. Alpine has no curl,
		# so finding it shows the Feature really ran.
		dc_config dc-feature <<EOF
{
  "image": "$ALPINE_IMAGE",
  "features": {
    "$DEVCONTAINER_FEATURE": { "installZsh": false, "installOhMyZsh": false, "upgradePackages": false }
  }
}
EOF
		dc_feature_build() {
			dc up dc-feature && dc exec dc-feature sh -c 'command -v curl'
		}
		check 3 devcontainer-feature-build "dc_feature_build"
		# Compose configs default to keeping the service command, so the main
		# service needs one that stays up. The top-level name fixes the
		# project name that cleanup uses.
		dc_config dc-compose <<EOF
{
  "dockerComposeFile": "compose.yaml",
  "service": "app",
  "workspaceFolder": "/"
}
EOF
		cat >"$WORK/$ID-dc-compose/.devcontainer/compose.yaml" <<EOF
name: $ID-dc-compose
services:
  app:
    image: $ALPINE_IMAGE
    command: sleep infinity
  web:
    image: $NGINX_IMAGE
EOF
		dc_compose() {
			dc up dc-compose && dc exec dc-compose sh -c \
				'for i in 1 2 3 4 5 6 7 8 9 10; do wget -q -O /dev/null http://web && exit 0; sleep 1; done; exit 1'
		}
		check 3 devcontainer-compose "dc_compose"
	else
		echo "  skip devcontainer not on PATH"
	fi
	if [ "$RUN_KIND" = 1 ]; then
		if command -v kind >/dev/null; then
			# kubelet exits if /dev/kmsg is missing, which happens when the
			# workspace itself has none. Mounting /dev/null in its place is the
			# usual workaround; the check name records that it was needed.
			local_kind_check=kind-create-cluster
			printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\n' >"$WORK/kind.yaml"
			if [ ! -e /dev/kmsg ]; then
				local_kind_check=kind-create-cluster-kmsg-workaround
				printf 'nodes:\n  - role: control-plane\n    extraMounts:\n      - hostPath: /dev/null\n        containerPath: /dev/kmsg\n' >>"$WORK/kind.yaml"
			fi
			check 3 "$local_kind_check" kind create cluster --name "$ID" --config "$WORK/kind.yaml" --wait 120s
		else
			echo "  skip kind not on PATH"
		fi
	fi
fi

python3 -I - "$RESULTS" <<'EOF'
import json, sys
rows = [r for r in map(json.loads, open(sys.argv[1])) if "check" in r]
passed = sum(r["status"] == "pass" for r in rows)
print(f"\n{passed}/{len(rows)} checks passed")
for r in rows:
    if r["status"] == "fail":
        print(f"  FAILED level {r['level']} {r['check']}: {r['detail']}")
EOF

[ "${#FAILED_LEVELS[@]}" -eq 0 ]
