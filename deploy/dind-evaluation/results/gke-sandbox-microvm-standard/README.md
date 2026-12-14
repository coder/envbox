# GKE Sandbox `microvm` on GKE Standard

GKE Sandbox with `type=microvm` is Google-managed Kata Containers with Cloud
Hypervisor: each pod runs in its own lightweight VM on a node pool with
nested virtualization. Docker runs as a privileged `dind` container inside
the pod's VM.

- **Run date:** 2026-12-14
- **Cluster:** the throwaway GKE Standard cluster of
  [`../kata-nested-virt-gke/`](../kata-nested-virt-gke/) (**GKE
  1.37.2-gke.1803000**, zonal us-central1-a, Regular channel, Dataplane V2,
  private nodes). Deleted after the run.
- **Node pool `microvm`:** 1 x **`n4-standard-8`**, created with
  `--sandbox type=microvm --enable-nested-virtualization` (gcloud 593 GA
  accepts `type=microvm` although its help lists only gVisor), default image
  **COS_CONTAINERD** (Container-Optimized OS, kernel 6.18.60+, containerd
  2.4.1), 100 GB Hyperdisk Balanced. GKE labels and taints it
  `sandbox.gke.io/runtime=microvm`.
- **RuntimeClass `microvm`** (GKE add-on): handler `kata-clh`, overhead
  `cpu: 250m, memory: 384Mi` (the docs say 130 MiB), and a `scheduling`
  block with the `sandbox.gke.io/runtime=microvm` node selector **and the
  NoSchedule toleration**: the template sets neither, and the workspace pod
  got both from the RuntimeClass
  ([`microvm-checks/l4-pod-scheduling.json`](microvm-checks/l4-pod-scheduling.json)).
- **Metadata server:** blocked by a NetworkPolicy as Google's docs require
  ([`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml)); HTTP to
  169.254.169.254 timed out from the pods.
- **Coder (Level 4):** Coder v2.39.6 over **HTTP** behind a source-limited
  GKE `LoadBalancer`; CLI v2.39.6 outside the cluster.
- Addresses, hostnames, node names and project identifiers are redacted.

## What works inside `microvm`

From a debug pod with the Option A spec ([`microvm-checks/`](microvm-checks/)):

| Question | Result |
|---|---|
| Privileged container admitted and effective | **yes**: `CapEff 000001ffffffffff`, `mount`, `mkfs`, dockerd with cgroup v2 nesting all work |
| Raw Block Hyperdisk PVC in the guest | **yes**: appears as `/dev/docker-disk` (virtio `vdb`), ext4 formatted and mounted on `/var/lib/docker` |
| `/sys/class/dmi/id/product_name` | `cloud-hypervisor` (`sys_vendor`: Cloud Hypervisor) |
| `uname -r` in the pod vs on the node | `6.6.94-g7b99f7ef5fbf` vs `6.18.60+` (COS) |
| Toleration from the RuntimeClass | yes, plus the node selector |

### Finding: downloads stall in `microvm` pods on N4 with COS (hardware GRO)

With the node as GKE created it, TCP downloads into a `microvm` pod stall
after a few hundred KB: Alpine's 528 KB APKINDEX completed in 0 to 1 of 5
tries, a 50 MB file from Cloud Storage never completed, and `apk add` in
the Option A pod never finished (the first Option A and Level 4 attempts
never started dockerd). DNS and TCP connects work. Not the NetworkPolicy
(same without it), not MTU (1200 to 1460 all flaky), not the remote (runc
pods on the same node and on the Ubuntu pools: 5 of 5 in under 1 s). The
pod's `tap0_kata` (fed by a tc mirred redirect from the pod's `eth0`) counts
TX drops, and the guest sees out-of-order segments.

Cause: **hardware GRO on the node's gve NIC** (`rx-gro-hw: on` on COS 6.18;
on the Ubuntu 6.8 nodes it is `off [fixed]`). With
`ethtool -K eth0 rx-gro-hw off` on the node (software GRO stays on), the
same tests passed 5 of 5 and 50 MB took 1 s; with GRO off but
`rx-gro-hw` on, 0 of 5 ([`microvm-checks/mtu-probe.txt`](microvm-checks/mtu-probe.txt)).
**Every result below was taken with `rx-gro-hw off` set on the node** from a
privileged host-network pod ([`microvm-checks/nodeshell.yaml`](microvm-checks/nodeshell.yaml)).
The setting doesn't survive a node recreate; a DaemonSet would be needed in
production, or a fix from Google.

## Option A

[`option-a/`](option-a/): the suite in a privileged `docker:dind` pod with
`runtimeClassName: microvm` (runner and pod as in
`../kata-nested-virt-gke/option-a/`).

| Checks | Sum of check times | Pod ready | EKS equivalent |
|---|---|---|---|
| 20/20 | 105.1 s | 19 s | none (closest: kata-clh on EKS, 20/20, 78.5 s) |

PSS dry-run: `restricted` and `baseline` reject (privileged), `privileged`
admits.

## Level 4

Template [`level4/template/main.tf`](level4/template/main.tf): the GKE Kata
template (`../kata-nested-virt-gke/level4/template/`) with runtime options
`microvm` (default) and `plain`, `runtimeClassName: microvm`, an optional
`compute_class` (Autopilot only, empty here), and **no init container**:

- First attempt: an init container formatted the Docker Block volume, then
  the `dind` container failed every start with `Failed to get Write lock for
  disk image: /dev/nvme0n2 ... The file is already locked` from Cloud
  Hypervisor ([`microvm-checks/l4-initcontainer-error.txt`](microvm-checks/l4-initcontainer-error.txt)).
  GKE's runtime (Kata runtime-rs) keeps the block device locked by the first
  container that used it; upstream Kata's Go runtime runs the same template.
- Fix: `dind` formats the disk on its first start (`blkid` check, then
  `apk add e2fsprogs` and `mkfs.ext4` only on a blank disk).

| # | Check | Result |
|---|---|---|
| | `coder ping` | relayed (DERP) |
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (ready 34.0 s after start) |

## Startup timing (N=5, warm node)

`timing-l4.sh` (method as in [`../kata-nested-virt-gke/README.md`](../kata-nested-virt-gke/README.md)),
template `microvm`, `runtime=microvm`. Raw data in
[`level4/timing/`](level4/timing/). The plain baseline is the Kata timing
run's plain pod on the same cluster
([`../kata-nested-virt-gke/level4/timing/`](../kata-nested-virt-gke/level4/timing/)).

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| microvm | 26 / 28.8 | 16 / 27.0 |
| plain (same cluster) | 18 / 58.2 | 14 / 14 |
