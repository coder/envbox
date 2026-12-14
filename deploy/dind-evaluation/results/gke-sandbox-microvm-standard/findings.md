# GKE Sandbox `microvm` on GKE Standard

GKE Sandbox with `type=microvm` is Google-managed Kata Containers with Cloud
Hypervisor. Each pod runs in its own lightweight VM on a node pool with
nested virtualization. Docker runs as a privileged `dind` container inside
the pod's VM. It's the closest GKE has to
[AWS Nitro Sandboxes](../nitro-sandbox-eks-auto/findings.md), here on
Standard. Autopilot is in
[`gke-sandbox-microvm-autopilot`](../gke-sandbox-microvm-autopilot/findings.md).

- **Run date:** 2026-12-14
- **Cluster:** the throwaway GKE Standard cluster of the
  [Kata VMM variants run](../kata-nested-virt-gke/findings.md), GKE
  1.37.2-gke.1803000, zonal us-central1-a, Regular channel, Dataplane V2,
  private nodes ([`cluster/up.sh`](cluster/up.sh)). Deleted after the run.
- **Node pool `microvm`:** 1 x `n4-standard-8`, created with
  `--sandbox type=microvm --enable-nested-virtualization`. gcloud accepts
  `type=microvm` although its help lists only gVisor. The image is GKE's
  default, `COS_CONTAINERD` (kernel 6.18.60+, containerd 2.4.1), with a
  100 GB Hyperdisk Balanced boot disk. GKE labels and taints the node
  `sandbox.gke.io/runtime=microvm`.
- **RuntimeClass `microvm`:** a GKE add-on. Handler `kata-clh`, pod overhead
  250m CPU and 384Mi (Google's docs say 130 MiB). Its `scheduling` block
  sets the `sandbox.gke.io/runtime=microvm` node selector **and the
  NoSchedule toleration**. The template sets neither, and the workspace pod
  got both from the RuntimeClass
  ([`microvm-checks/l4-pod-scheduling.json`](microvm-checks/l4-pod-scheduling.json)).
- **Metadata server:** blocked by a NetworkPolicy, as Google's docs require
  ([`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml)). HTTP to the
  metadata server timed out from the pods.
- **Pod (Option A):** [`option-a/suite-pod.yaml`](option-a/suite-pod.yaml),
  the Kata pod with `runtimeClassName: microvm`: privileged
  `docker:29.9.2-dind`, `/var/lib/docker` on a raw Block Hyperdisk formatted
  in the guest, 4 vCPU and 8 GiB.
- **Command:** `./run-suite.sh -k -c`, as root in the pod.
- **Coder (Level 4):** v2.39.6 by Helm over HTTP, behind a GKE
  `LoadBalancer` limited by source range, with the CLI on a workstation
  outside the cluster.
- **Tools:** Docker 29.9.2, kind v0.33.0, `@devcontainers/cli` 0.87.0.
- **Raw output:** [`option-a/`](option-a/), [`level4/`](level4/), and the
  debug probes in [`microvm-checks/`](microvm-checks/). Addresses,
  hostnames, node names and project identifiers are redacted.

## Result

**All 20 checks passed in a pod, and Level 4 passes.** Every result was
taken with a node workaround for a network stall (see below). kind needed
the suite's `/dev/kmsg` workaround, as on Kata.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 3.0 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 2.2 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 56.4 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 3.9 s |
| `devcontainer-feature-build` | 21.8 s |
| `devcontainer-compose` | 5.7 s |
| `kind-create-cluster-kmsg-workaround` | 56.4 s |

The sum of check times is 105.1 s. The pod was Ready in 19 s.

## What works inside `microvm`

From a debug pod with the Option A spec ([`microvm-checks/`](microvm-checks/)):

| Question | Result |
|---|---|
| Privileged container admitted and effective | **yes**: `CapEff 000001ffffffffff`; `mount`, `mkfs` and `dockerd` with cgroup v2 nesting all work |
| Raw Block Hyperdisk PVC in the guest | **yes**: it appears as `/dev/docker-disk` (virtio `vdb`), formatted ext4 and mounted on `/var/lib/docker` |
| `/sys/class/dmi/id/product_name` | `cloud-hypervisor` (`sys_vendor`: Cloud Hypervisor) |
| `uname -r` in the pod and on the node | `6.6.94-g7b99f7ef5fbf` in the pod, `6.18.60+` (COS) on the node |
| Toleration and node selector from the RuntimeClass | yes |

`docker info` reports overlayfs and cgroup v2 on the block disk
([`microvm-checks/privileged-block-docker.txt`](microvm-checks/privileged-block-docker.txt)).
The guest kernel is GKE's own, not the node's, and older than upstream
Kata's 6.18.62.

## Finding: downloads stall in `microvm` pods (hardware GRO)

With the node as GKE created it, TCP downloads into a `microvm` pod stall
after a few hundred KB. Alpine's 528 KB APKINDEX completed in 0 to 1 of 5
tries. A 50 MB file from Cloud Storage never completed. `apk add` in the
first Option A pod never finished, so `dockerd` never started. DNS and TCP
connects work.

What it isn't ([`microvm-checks/mtu-probe.txt`](microvm-checks/mtu-probe.txt)):

- Not the NetworkPolicy: the same stall without it.
- Not MTU: 1200 to 1460 were all flaky.
- Not the remote: runc pods on the same node and on the Ubuntu pools got
  5 of 5 in under 1 s.

The pod's `tap0_kata`, fed by a tc mirred redirect from the pod's `eth0`,
counts TX drops, and the guest sees out-of-order segments.

**Cause: hardware GRO on the node's gve NIC.** It's on by default on COS
6.18. On the Ubuntu 6.8 nodes it's `off [fixed]`
([`microvm-checks/nv-node-gro.txt`](microvm-checks/nv-node-gro.txt)), which
is why upstream Kata, including `kata-clh`, never hit the stall. The
probes on the `microvm` node:

| Node NIC setting | APKINDEX | 50 MB file |
|---|---|---|
| GRO off | 5 of 5 | 1 s |
| GRO on, `rx-gro-hw` off | 5 of 5 | not run |
| GRO off, `rx-gro-hw` on | 0 of 5 | not run |

So the fix is `ethtool -K eth0 rx-gro-hw off`, with software GRO left on.

**Every result in this folder was taken with `rx-gro-hw off` on the node**,
set from a privileged host-network pod
([`microvm-checks/nodeshell.yaml`](microvm-checks/nodeshell.yaml),
[`microvm-checks/node-gro-after.txt`](microvm-checks/node-gro-after.txt)).
**The setting isn't persistent.** It's lost when the node is recreated.
Production would need a privileged DaemonSet to set it, or a fix from
Google.

## Level 4 run (2026-12-14)

The template ([`level4/template/main.tf`](level4/template/main.tf)) is the
GKE Kata template with runtime options `microvm` (the default) and `plain`,
`runtimeClassName: microvm`, an optional `compute_class` for Autopilot
(empty here), and **no init container**.

- **An init container that formats the Block PVC leaves the disk image
  locked.** In the first attempt, an init container formatted Docker's
  block volume. The `dind` container then failed every start:
  `Cannot lock images of all block devices`, `Failed to get Write lock for
  disk image: /dev/nvme0n2`, `The file is already locked`
  ([`microvm-checks/l4-initcontainer-error.txt`](microvm-checks/l4-initcontainer-error.txt)).
  GKE's runtime is Kata runtime-rs with Cloud Hypervisor, and the block
  device stays locked by the first container that used it. Upstream Kata's
  Go runtime runs the same template.
- **Fix:** `dind` formats the disk on its first start. It checks with
  `blkid`, and runs `apk add e2fsprogs` and `mkfs.ext4` only on a blank
  disk, as the Option A pod does.

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (CLI start 7.8 s, agent ready 34.0 s after start) |

`coder ping` was relayed through DERP. Docker's block volume is a persistent
claim, so the pulled image and the named volume's file survive stop and
start.

## Startup time (create to agent ready)

`timing-l4.sh`: N=5, warm node, agent ready from build creation, template
`microvm` with `runtime=microvm`. Raw data in
[`level4/timing/`](level4/timing/). The plain baseline is the Kata timing
run's plain pod on the same cluster.

| Runtime | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| microvm | 26 / 28.8 s | 16 / 27 s |
| plain pod, no Docker | 18 / 58.2 s | 14 / 14 s |

At p50, `microvm` adds 8 s to create and 2 s to restart over the plain pod.
The plain create p95 comes from a single outlier (68 s).

## Security shape

Option A (root in the dind pod, from
[`option-a/security-shape.txt`](option-a/security-shape.txt)): full
capabilities, no seccomp filter, no user namespace, writable cgroup v2. In
Level 4, the `dev` container is uid 1000 with no effective capabilities and
passwordless `sudo` to the default capability set
([`level4/security-shape.txt`](level4/security-shape.txt)). `dockerd` is
privileged in the sidecar. All of it is inside the pod's VM, which is the
boundary. No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or `/dev/kmsg`.
`Seccomp: 0` in the guest matches Google's note that seccomp isn't
supported inside `microvm`.

Cluster side:

- **Pod Security rejects the pod at `restricted` and `baseline`** because of
  `privileged: true`, and `privileged` admits it
  ([`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)).
- **Node changes:** a node pool with `--sandbox type=microvm` and nested
  virtualization. GKE installs and manages the runtime and the
  RuntimeClass, so there's no kata-deploy or containerd edit. Tier C,
  managed.
- **Plus the GRO workaround**, which today needs a privileged host-network
  pod on every `microvm` node.
- Google requires the metadata NetworkPolicy for `microvm` pods.

## Workarounds and shortcuts

- `rx-gro-hw off` on the node, set by hand and not persistent (see above).
- Docker's disk is formatted by the `dind` container, not an init container.
- The metadata NetworkPolicy needed explicit egress to all pods and port 53
  with Dataplane V2. Without them, in-cluster DNS was blocked.
- The suite's tools were installed at run time, which is why the stall
  showed up first in `apk add`.

## Compared with EKS

EKS has no managed Kata. The closest equivalents are
[AWS Nitro Sandboxes](../nitro-sandbox-coder-workspace/findings.md) (managed,
on Auto Mode) and upstream `kata-clh` on nested-virt nodes
([`kata-nested-virt-eks`](../kata-nested-virt-eks/findings.md)).

| | GKE `microvm` (Standard) | Nitro Sandboxes (EKS Auto Mode) | `kata-clh` (EKS) |
|---|---|---|---|
| Option A | 20/20, 105.1 s | 20/20 | 20/20, 78.5 s |
| Level 4 | 21 to 24 pass | 21 to 24 pass | 21 to 24 pass |
| Create p50 / p95 | 26 / 28.8 s | 19 / 52.6 s | 17 / 18.8 s |
| Restart p50 / p95 | 16 / 27 s | 20 / 54.8 s | 12 / 12.0 s |
| Privileged `dockerd` inside | yes | yes | yes |
| Node changes | managed sandbox pool, plus the GRO workaround | none | kata-deploy |

- **The same answer as Nitro on Levels 1 to 4:** a privileged `dockerd` in
  a per-pod VM, with Docker's data on a block volume.
- **Unlike Nitro, it needs node work on GKE.** The pool must be Standard
  with nested virtualization, and the GRO workaround needs a privileged pod
  on the node. Nitro needed no node changes at all.
- Unlike upstream Kata, an init container can't share the block volume
  with `dind`.
- The plain baselines differ between clusters, so compare the overhead over
  the plain pod: about 8 s here at p50, about 7 s for Nitro.

## Not measured

- A persistent form of the GRO workaround, or whether Ubuntu `microvm`
  nodes avoid the stall.
- Cold-node startup and more samples.
- Other machine families (C4).
- Air-gapped installation.
