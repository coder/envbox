# KubeVirt on GKE Standard nested-virt nodes

The GKE run of the [EKS KubeVirt run](../kubevirt-eks-nested-virt/findings.md).
Each workspace is a full Ubuntu VM managed by KubeVirt, with Docker, the
Coder agent and the user's files inside it. Every root disk is a CDI clone
of an administrator-built golden image, the `kubevirt-golden` template from
the EKS Level 4 run.

- **Run date:** 2026-12-14
- **Cluster:** the throwaway GKE Standard cluster of the
  [Kata VMM variants run](../kata-nested-virt-gke/findings.md), GKE
  1.37.2-gke.1803000, zonal us-central1-a, Dataplane V2, private nodes
  ([`cluster/up.sh`](cluster/up.sh)). VMs ran on the `nv` pool: 3 x
  `n4-standard-8`, `UBUNTU_CONTAINERD` (Ubuntu 24.04.5, kernel
  6.8.0-1068-gke), nested virtualization. Deleted after the run.
- **KubeVirt v1.10.0 and CDI v1.67.0**, the same releases as on EKS
  ([`cluster/kubevirt-cr.core-872.yaml`](cluster/kubevirt-cr.core-872.yaml),
  [`cluster/cdi-cr.core-872.yaml`](cluster/cdi-cr.core-872.yaml)).
- **Storage:** Hyperdisk Balanced, because N4 takes no PD
  ([`cluster/storage-class-hyperdisk.yaml`](cluster/storage-class-hyperdisk.yaml)).
  The CDI StorageProfile uses `cloneStrategy: csi-clone`, because Hyperdisk
  supports same-zone disk clones. EKS used a snapshot clone.
- **Golden image** ([`level4/golden-image/`](level4/golden-image/)): the EKS
  build on Hyperdisk. CDI imported the Ubuntu 24.04 cloud image in 33 s. The
  build VM ran for 85 s, installed Docker 29.1.3 from Ubuntu, Node.js
  v22.23.5 and `@devcontainers/cli` 0.87.0, and powered itself off. It took
  3.5 minutes in all.
- **Coder:** v2.39.6 by Helm over HTTP, behind a GKE `LoadBalancer` limited
  by source range, with the CLI on a workstation outside the cluster.
- **Template:** [`level4/template/`](level4/template/), the EKS
  `kubevirt-golden` template unchanged, with `storage_class:
  hyperdisk-balanced`. Its defaults are 2 vCPU, 4 GiB and a 40 GiB root
  disk.
- **Command:** `./run-suite.sh -k -c` as `coder` in the VM over `coder ssh`,
  with `TMPDIR=$HOME/tmp` ([`option-a/run-a-golden.sh`](option-a/run-a-golden.sh)).
  It ran from the workstation through the load balancer. EKS used a toolbox
  pod in the cluster.
- **Tools (guest):** Ubuntu 24.04.5, kernel 6.8.0-147, Docker 29.1.3,
  Compose 2.40.3 and Buildx 0.30.1 from the Ubuntu archive, kind v0.33.0,
  `@devcontainers/cli` 0.87.0.
- **Raw output:** [`option-a/results.jsonl`](option-a/results.jsonl),
  [`option-a/security-shape.txt`](option-a/security-shape.txt),
  [`option-a/guest.txt`](option-a/guest.txt),
  [`option-a/virsh-domain.txt`](option-a/virsh-domain.txt),
  [`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt), and
  [`level4/`](level4/). Addresses, hostnames, node names and project
  identifiers are redacted.

## Result

**All 20 checks passed, with no workarounds.** kind needs no `/dev/kmsg`
fix, as on EKS. The sum of check times is 90.1 s. The agent was ready 100 s
after create.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 3.2 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 1.5 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 48.0 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 1.4 s |
| `devcontainer-feature-build` | 25.5 s |
| `devcontainer-compose` | 1.9 s |
| `kind-create-cluster` | 48.0 s |

The VM here is 2 vCPU and 4 GiB, the golden template's defaults. EKS ran
Option A at 4 vCPU and 8 GiB with the cloud-image template.

## Hardware KVM evidence

- `virsh dumpxml` in the launcher: `<domain type='kvm'>`, 2 vCPUs, 4 GiB,
  and the CPU model `GraniteRapids`
  ([`option-a/virsh-domain.txt`](option-a/virsh-domain.txt)).
- In the guest, `systemd-detect-virt` is `kvm` and DMI reports `KubeVirt`
  ([`option-a/guest.txt`](option-a/guest.txt)).
- The guest has `/dev/kvm`, as on EKS. Running VMs inside the workspace
  wasn't tested.

## Level 4 run (2026-12-14)

One workspace with `devcontainer_demo=true` and the parameter defaults.

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (CLI start 18.5 s, agent ready 51.2 s after start) |

`coder ping` was relayed through DERP.

## Startup time (create to agent ready)

`timing-l4.sh`: N=5, warm nodes, agent ready from build creation, template
`kubevirt-golden` with its defaults and no dev container demo. Raw data in
[`level4/timing/`](level4/timing/). The plain baseline is the Kata timing
run's plain pod on the same cluster.

| Workspace | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| kubevirt-golden | 76 / 79.8 s | 50 / 52 s |
| plain pod, no Docker | 18 / 58.2 s | 14 / 14 s |

- **The clone is fast on Hyperdisk.** CDI used `cloneType: csi-clone`
  ([`option-a/clone-type.json`](option-a/clone-type.json)). The clone took
  about 18 s from the target PVC to `CloneSucceeded`
  ([`option-a/clone-events.txt`](option-a/clone-events.txt)).
- **Restart is a full VM boot** with everything already on disk, about 36 s
  more than a plain pod restart at p50.
- The plain create p95 comes from a single outlier (68 s).

## Security shape

Inside the VM, from [`level4/security-shape.txt`](level4/security-shape.txt):

- `coder` is uid 1001 in the golden image, with passwordless `sudo` and
  full capabilities through it, so it's root in the VM. No seccomp on the
  user's shell and no user namespace.
- `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` and `/dev/kmsg` all exist.
- **The VM is the boundary:** its own kernel and its own root disk, which
  holds `/home/coder` and `/var/lib/docker`.

Cluster side:

- **The workspace pod (`virt-launcher`) passes Pod Security `baseline`**
  ([`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)). It runs as uid 107,
  non-root, with all capabilities dropped except `NET_BIND_SERVICE` and no
  privilege escalation ([`option-a/virt-launcher-pod.yaml`](option-a/virt-launcher-pod.yaml)).
  `restricted` rejects it only because `guest-console-log` and `compute`
  set no seccomp profile. The same as EKS.
- The privilege moves into KubeVirt itself: `virt-handler` is a privileged
  DaemonSet on every VM node, and the operator, `virt-api`,
  `virt-controller` and CDI are cluster-wide components.
- Nodes need nested virtualization, which GKE sets only on a new node pool.
  Tier C.

## Workarounds and shortcuts

- **KubeVirt 1.10 requires a control-plane node for `virt-operator`, on GKE
  too.** Upstream `virt-operator` stayed Pending for 180 s with `0/6 nodes
  are available: 2 node(s) had untolerated taint(s), 4 node(s) didn't match
  Pod's node affinity/selector`. GKE's control plane isn't a Node, so
  nothing matches the control-plane or master label. The EKS patch removes
  that requirement. With it, the operator ran, and KubeVirt and CDI were
  `Available` 2 minutes later.
- The Option A step that records the launcher's PSS dry-run missed the pod
  at first: `virt-launcher` pods are named after the VM's UUID, not the
  workspace. [`option-a/kv-pod-facts.sh`](option-a/kv-pod-facts.sh) took
  them from a golden timing workspace instead.
- The suite's kind was installed in the VM at run time.

## Compared with EKS

| | GKE (this run) | EKS ([`kubevirt-eks-nested-virt`](../kubevirt-eks-nested-virt/findings.md)) |
|---|---|---|
| Option A | 20/20, 90.1 s (2 vCPU, 4 GiB) | 20/20, 77.3 s (4 vCPU, 8 GiB) |
| Level 4 | 21 to 24 pass | 21 to 24 pass |
| Golden create p50 / p95 | 76 / 79.8 s | 149 / 156 s |
| Golden restart p50 / p95 | 50 / 52 s | 26 / 36 s |
| Clone method | CSI clone of Hyperdisk | snapshot clone of EBS |
| `virt-operator` patch | needed | needed |

- **The same result on both clouds**, with the same template.
- **Create takes about half the EKS time.** The CSI clone of Hyperdisk
  replaces EKS's snapshot and restore, which was the slow step there.
- **Restart is slower on GKE.** The causes weren't isolated. The VM here
  has half the vCPUs and memory of the EKS Option A VM, so the Option A
  totals don't compare like for like either.
- Pod Security results and the cluster-side privilege are the same.

## Not measured

- The golden template at 4 vCPU and 8 GiB, to match EKS.
- Cold-node startup, live migration, node drain and KubeVirt upgrades.
- KubeVirt on COS nodes.
- Air-gapped installation on GKE.
