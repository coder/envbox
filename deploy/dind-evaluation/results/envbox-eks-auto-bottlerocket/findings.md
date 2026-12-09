# Envbox 0.6.9 on EKS Auto Mode with Bottlerocket

The status quo: Envbox runs Sysbox and a private `dockerd` in a privileged
outer pod, and the workspace in an unprivileged inner container. This
re-tests the August 2026 PLAT-370 spike
([`eks-auto-mode-bottlerocket-envbox-experiment`](https://github.com/coder/envbox/tree/george/plat-370-eks-dind-experiment/deploy/plat-370-experiments/eks-auto-mode-bottlerocket-envbox-experiment),
Envbox 0.6.7) on current versions with the shared suite, in a pod
(Option A) and as Coder workspaces (Option B).

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 Auto Mode cluster in us-east-2
  ([`manifests/cluster.yaml`](manifests/cluster.yaml)). Deleted after the
  run.
- **Node:** a dedicated NodePool ([`manifests/nodepool.yaml`](manifests/nodepool.yaml))
  with one `m6i.2xlarge` (August used `m6i.large`, too small for a 4-CPU
  workspace). Bottlerocket 2026.11.18, kernel 6.18.62, containerd 2.2.10.
  The NodePool adds a startup taint, and August's node-prep DaemonSet
  ([`manifests/node-prep.yaml`](manifests/node-prep.yaml)) removes it only
  after setting the sysctls Sysbox needs (`user.max_user_namespaces` is 0 on
  Bottlerocket). The negative-control switch was removed; nothing else
  changed.
- **Pod (Option A):** [`manifests/envbox-smoke.yaml`](manifests/envbox-smoke.yaml),
  August's baseline pod with `ghcr.io/coder/envbox:0.6.9`
  (`sha256:13e4477e...`, includes the Bottlerocket cgroup fix from #181),
  `CODER_CPUS=4` and `CODER_MEMORY` 8 GiB. The inner image is August's
  `envbox/enterprise-base:ubuntu`. The workspace volume is a 50 GiB EBS
  claim.
- **Command:** `./run-suite.sh -k -c -o results/envbox-eks-auto-bottlerocket`,
  run as `coder` in the inner container (`docker exec -u coder
  workspace_cvm`).
- **Tools (inner container):** Ubuntu 20.04.5, Docker 23.0.1, Compose
  v2.16.0, Buildx v0.10.2 (all from the inner image), kind v0.33.0,
  `@devcontainers/cli` 0.87.0. Outer side: Docker 29.2.1 and Sysbox CE 0.7.1,
  bundled in Envbox.
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt) (inner container),
  [`envbox-shape.txt`](envbox-shape.txt) (outer and inner),
  [`pss-dryrun.txt`](pss-dryrun.txt), [`kind-probe.txt`](kind-probe.txt)

## Result

19 of 20 checks passed. Everything except kind works: limits (4 CPUs, 8 GiB),
network isolation, Compose and all three dev container checks.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 1.9 s |
| 2. Image builds | 4 of 4 passed | multi-stage build, 1.0 s |
| 3. Compose, dev containers and kind | 4 of 5 passed | `devcontainer-feature-build`, 11.2 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 2.0 s |
| `devcontainer-feature-build` | 11.2 s |
| `devcontainer-compose` | 2.8 s |
| `kind-create-cluster` | **fail** |

### Why kind fails: Sysbox and the new mount API

kind's node container restarts in a loop because its entrypoint can't
remount `/sys` or make `/` shared ("permission denied"). The cause is the
mount syscalls that current util-linux uses, not privilege
([`kind-probe.txt`](kind-probe.txt)):

- In a nested `--privileged` container, `mount --make-rshared /` works with
  busybox and with every flag kind passes to `docker run`.
- It fails in the `kindest/node:v1.37.0` image (kind v0.33.0's default),
  whose util-linux 2.41.5 uses the fd-based mount API (`mount_setattr` and
  related calls). Forcing classic `mount(2)` in the same image
  (`LIBMOUNT_FORCE_MOUNT2=always`) works.
- So Sysbox 0.7.1 doesn't support the new mount API inside its containers.
  Any nested tool on a recent distribution that remounts things will hit the
  same wall, not only kind.
- **Workaround:** an older node image whose util-linux predates the new
  API. `kind create cluster --image kindest/node:v1.31.0` worked in 38 s. But
  Kubernetes 1.31 is out of support, and the gap widens with each kind
  release, so this is a limit, not a fix.

## Startup

Option A, single runs, in the pod (not p50/p95). "Usable" means the inner
container exists and its `docker info` answers:

- **First pod on a new node: 75 s** (46 s to Running). Includes Auto Mode
  launching the `m6i.2xlarge`, node prep, and the first pull of the inner
  image.
- **Recreated pod, same node and volume: 24 s** (19 s to Running). August
  measured about 50 s for the same step on 0.6.7, with 1 CPU on an
  `m6i.large`.

Option B, Coder v2.39.6 workspaces on the same cluster. Template:
[`coder/main.tf`](coder/main.tf), from `examples/templates/kubernetes-envbox`
with Envbox pinned to 0.6.9, the inner image
`codercom/enterprise-base:ubuntu-20261112`, the Envbox NodePool's selector
and toleration, 4 CPUs and 8 GB, and in-cluster authentication. Timed from
build creation to agent Ready, with Docker answering inside as part of the
startup script. Raw data and scripts are in [`coder/`](coder/).

| Workspace | What's measured | N | Ready p50 | Ready p95 |
|---|---|---|---|---|
| Envbox | create (new home volume, so the inner image is pulled every time) | 5 | 41 s | 48.8 s |
| Envbox | stop and start (volume and image cache kept) | 5 | 23 s | 31 s |
| Plain pod, no Docker, same warm node | create | 5 | 10 s | 23.2 s |
| Plain pod, warm general-purpose node | stop and start | 5 | 5 s | 8.4 s |

- Envbox adds about 30 s to a create and about 18 s to a restart. The
  restart cost is Sysbox, the outer `dockerd` and starting the inner
  container. The create cost adds pulling the inner image into the new
  volume, which is Envbox's per-workspace image cache problem (CORE-244).
- The first plain round (24 s) includes pulling the workspace image onto the
  node. A first run of plain workspaces without the node pin landed on new
  general-purpose nodes and took 37 s ([`coder/timing-create.jsonl`](coder/timing-create.jsonl));
  it's kept for reference but isn't the baseline.

## Security shape

Inside (the inner container, what the user gets), from
[`security-shape.txt`](security-shape.txt) and [`envbox-shape.txt`](envbox-shape.txt):

- `coder` is uid 1000 with passwordless sudo. Root in the inner container
  maps to host uid 100000 (a range of 65536) through Sysbox's user
  namespace. It has full capabilities inside that namespace and the
  `sysbox-runc` seccomp filter.
- `docker inspect workspace_cvm`: `runtime=sysbox-runc`, `privileged=false`,
  CPU quota 4 CPUs, memory 8 GiB.
- Its cgroup is read-only to `coder`. There's a `/dev/kmsg`, but no
  `/dev/kvm`, `/dev/fuse` or `/dev/net/tun`.
- Bottlerocket's SELinux runs the inner container as `control_t`.

Outside (the Kubernetes pod):

- **The outer pod is `privileged: true`, root, full capabilities, no
  seccomp, no user namespace**, with host paths `/usr/src` and
  `/lib/modules`. Everything inside depends on Envbox and Sysbox keeping the
  inner container contained. A Sysbox escape is a node escape.
- Pod Security rejects the pod at `restricted` and `baseline`
  ([`pss-dryrun.txt`](pss-dryrun.txt)): `privileged`, the `hostPath`
  volumes and seccomp `Unconfined`. Only `privileged` admits it.
- Node side: a dedicated NodePool with a startup taint, and a privileged
  node-prep DaemonSet that writes host sysctls. No runtime install or
  operator. Works on Auto Mode, but only because Auto Mode allows privileged
  pods.

## Workarounds and shortcuts

- The node-prep DaemonSet and startup taint, as in August. Without them,
  Sysbox can't create user namespaces on Bottlerocket.
- The suite's kind and Node.js were installed at run time in the inner
  container.
- The inner image is old: Ubuntu 20.04 and Docker 23.0.1 in Option A. The
  Coder template used the current `enterprise-base` image instead.

## Not measured

- The Dev Containers sub-agent in an Envbox workspace.
- Startup on a cold node in Option B, and node replacement (August covered
  that for 0.6.7).
- GKE Standard.
- Air-gapped installation (Envbox pulls the inner image itself).
