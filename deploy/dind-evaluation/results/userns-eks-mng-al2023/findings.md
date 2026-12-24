# Native user namespaces on an EKS AL2023 managed node group

Rootful `dockerd` in an ordinary pod with its own user namespace
(`hostUsers: false`): no Envbox, no Sysbox, no VM. This re-tests the August
2026 PLAT-370 spike
([`eks-mng-amazon-linux-userns-rootful-dind-experiment`](https://github.com/coder/envbox/tree/george/plat-370-eks-dind-experiment/deploy/plat-370-experiments/eks-mng-amazon-linux-userns-rootful-dind-experiment),
`cgroup-writable-runtime/`) on current versions with the shared suite.

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 cluster in us-east-2
  ([`cluster.yaml`](cluster.yaml)). One managed node group with one
  `m6i.2xlarge`: Amazon Linux 2023.12.20261204, kernel 6.18.65, containerd
  2.3.7. EBS CSI through pod identity. Deleted after the run.
- **Node change:** an `overrideBootstrapCommand` NodeConfig that adds a
  containerd runtime handler `runc-cgroup-writable`: stock runc with
  `cgroup_writable = true`. The
  [`runtimeclass.yaml`](runtimeclass.yaml) RuntimeClass selects it.
- **Pod:** [`suite-pod.yaml`](suite-pod.yaml), from August's
  `rootful-dind-targeted-capabilities.yaml`:
  - `hostUsers: false`, `privileged: false`;
  - capabilities `SYS_ADMIN` and `NET_ADMIN` added, `procMount: Unmasked`,
    seccomp `Unconfined`, `allowPrivilegeEscalation: true`;
  - the entrypoint moves its processes into a child cgroup and enables the
    controllers, so `dockerd` can create sibling cgroups;
  - `/var/lib/docker` on a 50 GiB EBS volume; 4 vCPU and 8 GiB.
- **Command:** `./run-suite.sh -k -c -o results/userns-eks-mng-al2023`,
  run with `kubectl exec` as root inside the pod.
- **Tools:** Docker 29.9.2 (`docker:29.9.2-dind`; August used 27.5.1, and 29
  needed no changes), Compose v5.6.1, Buildx v0.38.1, kind v0.33.0,
  `@devcontainers/cli` 0.87.0.
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt),
  [`pss-dryrun.txt`](pss-dryrun.txt), [`sysfs-probe.txt`](sysfs-probe.txt)

## Result

19 of 20 checks passed. Everything except kind works, including limits,
network isolation, Compose and all three dev container checks.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 1.2 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 0.8 s |
| 3. Compose, dev containers and kind | 4 of 5 passed | `devcontainer-feature-build`, 12.5 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 1.1 s |
| `devcontainer-feature-build` | 12.5 s |
| `devcontainer-compose` | 1.4 s |
| `kind-create-cluster-kmsg-workaround` | **fail** |

### Why kind fails: no privileged nested containers

kind's node container is `--privileged`. runc then mounts a read-write
`sysfs` for it, and the kernel refuses with `operation not permitted`.

- The pod's own `/sys` is mounted read-only, as for every pod that isn't
  `privileged: true`.
- Inside a user namespace, the kernel only allows a new sysfs mount that's no
  less restrictive than the one already visible. A read-only mount works; a
  read-write one doesn't ([`sysfs-probe.txt`](sysfs-probe.txt)).
- So `docker run --privileged` fails in this workspace, and anything built on
  it fails too: kind, nested dind and some CI images.
- Kubernetes has no setting for a writable `/sys` short of `privileged: true`,
  so there's no workaround in the pod spec. August didn't test kind or
  privileged nested containers.

## Startup (single run, not p50/p95)

- **Pod Ready in 11 s** on the warm node, including attaching the EBS volume
  and pulling `docker:dind`. "Ready" means `docker info` answers. No Coder
  workspace was measured (Option A only).

## Security shape

Inside the pod, from [`security-shape.txt`](security-shape.txt):

- Root in the pod maps to host uid 1694695424 (a range of 65536). The pod's
  capabilities, including `SYS_ADMIN` and `NET_ADMIN`, apply only to
  resources its user namespace owns.
- No seccomp filter, `/proc` unmasked. cgroup v2 is writable through the
  `cgroup_writable` handler.
- No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or `/dev/kmsg`.
- It shares the node's kernel. The boundary is the user namespace, not a VM,
  so a kernel bug reachable from inside a user namespace with no seccomp
  filter is a node compromise. That's a larger kernel surface than a default
  pod exposes.

Cluster side:

- **Not privileged, but Pod Security still rejects it at `restricted` and
  `baseline`** ([`pss-dryrun.txt`](pss-dryrun.txt)):
  - `restricted`: rejected for `allowPrivilegeEscalation`, the added
    capabilities, `procMount: Unmasked` and seccomp `Unconfined`;
  - `baseline`: rejected only for `SYS_ADMIN` and `NET_ADMIN`, and seccomp
    `Unconfined`. With `hostUsers: false`, `baseline` allows
    `procMount: Unmasked`;
  - `privileged`: admitted.

  A policy engine could admit exactly this shape (user namespace required,
  only these two capabilities), which is easier to defend than
  `privileged: true`.
- **Node change:** a containerd runtime handler with `cgroup_writable`,
  set through the node group's bootstrap NodeConfig. That needs managed or
  self-managed nodes (Tier B). It can't be done on EKS Auto Mode, and August
  found it fails on Bottlerocket.
- No operators, no extra daemons, no special instance types.

## Workarounds and shortcuts

- The entrypoint moves the pod's processes into a child cgroup before
  starting `dockerd`, as August did. A real template would bake this in.
- The suite's tools were installed with `apk` and `npm` at run time.

## Not measured

- A Coder workspace (agent, Dev Containers sub-agent, startup p50 and p95).
- Persistence across pod restarts, and running several workspaces on one
  node.
- GKE (whether GKE Standard can set `cgroup_writable`), and Bottlerocket on
  current versions.
- Air-gapped installation.
