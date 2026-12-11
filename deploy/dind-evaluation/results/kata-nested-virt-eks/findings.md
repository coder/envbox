# Kata Containers VMM variants on EKS with nested virtualization

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 cluster in us-east-2 with a managed node
  group of two `c8i.2xlarge` nodes (EKS-optimized Amazon Linux 2023, kernel
  6.18.65). The nodes use a launch template that sets
  `CpuOptions.NestedVirtualization=enabled` and a 100 GB gp3 root disk
  ([`cluster/`](cluster/)). It's based on the PLAT-370
  `eks-managed-node-groups-nested-virt-136` spike. The cluster was deleted
  after the run.
- **Kata:** kata-deploy 4.4.0 (Helm, OCI chart) with only the `qemu`, `clh`
  and `dragonball` shims ([`cluster/kata-values.yaml`](cluster/kata-values.yaml)).
  That gives the RuntimeClasses `kata-qemu` (QEMU, Go runtime),
  `kata-clh` (Cloud Hypervisor, Go runtime) and `kata-dragonball` (the VMM
  built into the Rust runtime). Kata runs on the node and uses the host's
  `/dev/kvm` directly, so no KVM device plugin was needed. Firecracker
  (`fc`) wasn't tested: it needs a devmapper thin pool on every node.
- **Option A, the suite in a pod:** [`option-a/`](option-a/). It's a
  privileged `docker:29.9.2-dind` pod for each RuntimeClass, sized at 4 vCPU
  and 8 GiB, run as root with `kubectl exec`.
- **Option B, Coder workspaces:** [`option-b/`](option-b/). Coder v2.39.6 by
  Helm, with the same template shape as
  [`nitro-sandbox-coder-workspace`](../nitro-sandbox-coder-workspace/findings.md):
  a `dev` container (uid 1000) plus a privileged dind sidecar in the Kata VM,
  and a `runtime` parameter (`kata-qemu`, `kata-clh`, `kata-dragonball` or
  `plain`).

## Result

**All three VMMs pass 20 of 20**, after two storage fixes (see "Setup
findings"):

| VMM | Option A | Feature build | kind | Pod Ready (Option A) |
|---|---|---|---|---|
| QEMU (`kata-qemu`) | 20 of 20 | 14.1 s | 46.1 s | 14 s |
| Cloud Hypervisor (`kata-clh`) | 20 of 20 | 13.8 s | 49.8 s | 14 s |
| Dragonball (`kata-dragonball`) | 20 of 20 | 11.5 s | 38.8 s | 21 s |

The guests report their VMMs: `QEMU Standard PC (Q35 + ICH9)`,
`Cloud Hypervisor` and `DRAGONBALL10` (dmesg, first run). All use guest kernel
6.18.62, with 5 vCPUs (4 plus Kata's default 1) and about 8 to 10 GiB.

**Option B on `kata-qemu`:** 20 of 20 from the workspace user in a real Coder
workspace (Feature build 14.3 s, kind 47.6 s). The **Dev Containers
sub-agent connected**, as it did on Nitro.

## Startup time (create to agent Ready)

Five workspaces for each runtime, alternating, each deleted before the next.
Times are from the Coder API, from build creation. Warm nodes, no node
launches. The Kata workspaces include creating and attaching a 30 GiB EBS
block volume for `/var/lib/docker` (an ephemeral volume) and waiting for
`dockerd`. The plain pod has neither.

| Runtime | Agent ready p50 / p95 | Runs |
|---|---|---|
| Plain pod, no Docker | **14 / 15.6 s** | 12, 16, 14, 14, 14 |
| Kata + QEMU | **19 / 19.8 s** | 19, 19, 19, 20, 19 |
| Kata + Cloud Hypervisor | **20 / 20 s** | 19, 20, 19, 20, 20 |
| Kata + Dragonball | **19 / 19.8 s** | 19, 18, 19, 20, 18 |

**The VMM barely matters for startup:** the three are within a second of
each other, about 5 to 6 s over a plain pod. For comparison, Nitro Sandboxes
was 17 s against a 10 s plain pod on its own cluster. The plain baselines
differ between the clusters, so compare the overhead, not the absolute
numbers.

## Setup findings

These cost most of the time, and any Kata template has to handle them.

1. **`/var/lib/docker` can't be an `emptyDir` on the Go-runtime VMMs.**
   QEMU and Cloud Hypervisor share an `emptyDir` (and the container root
   filesystem) from the host over virtio-fs. overlayfs can't use virtio-fs as
   its upper layer, so every `docker run` and build fails with
   `failed to mount ... fstype: overlay ... err: invalid argument`. With an
   `emptyDir`, both scored 3 of 20. Dragonball handled the `emptyDir`
   differently and got 19 of 20. Probes on `kata-qemu`:

   | `/var/lib/docker` on | Result |
   |---|---|
   | `emptyDir` or container root filesystem (virtio-fs) | overlay mount fails |
   | `emptyDir` with `medium: Memory` (tmpfs in the guest) | works, but images use the pod's memory |
   | `--storage-driver=overlay2` on virtio-fs | `dockerd` exits |
   | `--storage-driver=vfs` | works, but copies every layer in full |
   | **Raw EBS block volume (`volumeMode: Block`), ext4 inside the guest** | **works**: Kata hot-plugs it as a virtio-blk disk |

   The block volume is what the results use. The `docker:dind` image has no
   `mkfs`, so Option A installs `e2fsprogs` and Option B formats the disk in
   an init container using the workspace image. Note that busybox `blkid`
   exits 0 on a blank disk, so check the type it reports.
2. **Keep the dind image's entrypoint.** Overriding the container command to
   mount the disk and then `exec dockerd` skips `dockerd-entrypoint.sh`,
   which sets up cgroup v2 nesting. Without it, memory and CPU limits and kind
   fail (17 of 20). Run `exec dockerd-entrypoint.sh dockerd ...` after the
   mount.
3. **The Docker socket shared with a sidecar must be on a guest tmpfs.** A
   plain `emptyDir` is virtio-fs again: both containers see the socket file
   with the right permissions, but connections fail ("Cannot connect to the
   Docker daemon"). `emptyDir` with `medium: Memory` fixes it. The same
   template works unchanged on Nitro Sandboxes, so this is Kata-specific.
4. Bind mounts need a path both containers share, as on Nitro. The suite ran
   with `TMPDIR=$HOME/tmp`.
5. The kata-deploy Helm release showed `failed` because the CLI session ended
   during `--wait`. The install Job had completed on both nodes
   (`katacontainers.io/kata-runtime=true`), and the RuntimeClasses worked.

## Security shape

Option A (root in the dind pod): full capabilities, no seccomp filter, no
user namespace. Option B (`dev` container): uid 1000 with no effective
capabilities, passwordless `sudo` to root with the default capability set.
`dockerd` is privileged in the sidecar. In both cases, all of it is inside the
Kata VM, which is the boundary. There's no `/dev/kvm` or `/dev/kmsg` in the
guest.

Cluster side:

- **Node changes:** nested virtualization in the launch template, and the
  kata-deploy Job, which installs the Kata runtime and configures containerd
  on each node as a privileged DaemonSet-style Job. This is Tier C: a mutable
  node group on instances with nested virtualization.
- **Pod Security:** the dind container sets `privileged: true`, so `baseline`
  and `restricted` reject the pod, the same as on Nitro.
- **No operators** beyond kata-deploy's install Job. The `c8i.2xlarge` nodes
  cost $0.375/hr on demand in us-east-2. I didn't check whether nested
  virtualization changes the price.

## Not measured yet

- Firecracker (`kata-fc`), which needs a devmapper thin pool on each node.
- Cold-node and stopped-workspace restart timing, and more samples.
- How dogfood's `coder-kata` stores `/var/lib/docker`. It passes with
  Docker 27.5.1 and overlay2, so it presumably avoids virtio-fs for Docker's
  data, but its template isn't readable to us.
- Network policy and egress controls, air-gapped installation, and GKE.

## Level 4 run (2026-12-11)

Run against our own Coder v2.39.6 over HTTP, behind a load balancer limited
by source IP, with the `coder` CLI on a workstation outside the cluster.
Details, raw output and the template diff are in [`level4/`](level4/README.md).
The template now keeps Docker's block volume as a persistent claim outside
`start_count`, so images and volumes survive stop and start.

| # | Check | QEMU | Cloud Hypervisor | Dragonball |
|---|---|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 | pass, 20/20 | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass | pass | pass |
| 23 | `coder-port-forward` | pass | pass | pass |
| 24 | `restart-persistence` | pass | pass | pass |

- `coder ping` was relayed through DERP for every runtime; there is no
  direct UDP path from outside to the pods.
- The suite needs `TMPDIR` on the shared home volume (`$HOME/tmp`). With the
  default `/tmp`, the two dev container checks fail, because the bind-mount
  source isn't visible to the sidecar's `dockerd`.

Startup with the persistent template (N=5, warm nodes, agent ready from build
creation):

| Runtime | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| kata-qemu | 17 / 17.8 s | 19 / 26.4 s |
| kata-clh | 17 / 18.8 s | 12 / 12.0 s |
| kata-dragonball | 18 / 19.8 s | 13 / 15.4 s |
| plain pod, no Docker | 12 / 15.6 s | 4 / 5.6 s |

The earlier run with an ephemeral Docker volume measured create p50 19 to
20 s against 14 s for a plain pod. The persistent volume doesn't slow create.
