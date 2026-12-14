# KubeVirt (golden image) on nested-virt GKE Standard

Each workspace is a full Ubuntu VM managed by KubeVirt, with Docker, the
Coder agent and the user's files inside it. Its root disk is a CDI clone of
an administrator-built golden image.

- **Run date:** 2026-12-14
- **Cluster:** the throwaway GKE Standard cluster of
  [`../kata-nested-virt-gke/`](../kata-nested-virt-gke/) (**GKE
  1.37.2-gke.1803000**, zonal us-central1-a, Dataplane V2, private nodes).
  VMs ran on the `nv` pool: 3 x **`n4-standard-8`**, **`UBUNTU_CONTAINERD`**
  (Ubuntu 24.04.5 LTS, kernel 6.8.0-1068-gke), nested virtualization.
  Deleted after the run.
- **KubeVirt v1.10.0 and CDI v1.67.0**
  ([`cluster/kubevirt-cr.core-872.yaml`](cluster/kubevirt-cr.core-872.yaml),
  [`cluster/cdi-cr.core-872.yaml`](cluster/cdi-cr.core-872.yaml)). **The EKS
  virt-operator patch was needed on GKE too:** upstream `virt-operator`
  stayed Pending for 180 s (`0/6 nodes are available: 2 node(s) had
  untolerated taint(s), 4 node(s) didn't match Pod's node affinity/selector`).
  It requires a node labelled control-plane or master, and GKE's control
  plane isn't a Node. With the affinity removed (the EKS patch), the operator
  ran, and KubeVirt and CDI were `Available` 2 min later.
- **Storage:** Hyperdisk Balanced (N4 takes no PD). The CDI StorageProfile
  uses **`cloneStrategy: csi-clone`** (Hyperdisk supports same-zone disk
  clones) instead of EKS's snapshot clone.
- **Golden image** ([`level4/golden-image/`](level4/golden-image/)): the EKS
  build on Hyperdisk. Import of the Ubuntu 24.04 cloud image took 33 s, the
  build VM ran 85 s (Docker 29.1.3 from Ubuntu, Node.js v22.23.5,
  `@devcontainers/cli` 0.87.0) and powered itself off; 3.5 min in all.
- **Coder:** Coder v2.39.6 over **HTTP** behind a source-limited GKE
  `LoadBalancer`; CLI v2.39.6 outside the cluster.
- Addresses, hostnames, node names and project identifiers are redacted.

## Option A: suite in the VM

As on EKS (`../kubevirt-eks-nested-virt/`): `./run-suite.sh -k -c` as
`coder` inside a `kubevirt-golden` workspace VM over `coder ssh`, here from
the workstation through the load balancer instead of a toolbox pod, with
`TMPDIR=$HOME/tmp` ([`option-a/run-a-golden.sh`](option-a/run-a-golden.sh)).
Template defaults: 2 vCPU, 4 GiB, 40 GiB root (EKS Option A: 4 vCPU, 8 GiB
with the cloud-image template).

| Checks | Sum of check times | Agent ready after create | EKS (kubevirt-eks-nested-virt) |
|---|---|---|---|
| 20/20 | 90.1 s | 100 s | 20/20, 77.3 s |

Guest ([`option-a/guest.txt`](option-a/guest.txt)): Ubuntu 24.04.5, kernel
6.8.0-147, Docker 29.1.3, `/dev/kvm` present, DMI `KubeVirt`, KVM.
The libvirt domain ([`option-a/virsh-domain.txt`](option-a/virsh-domain.txt))
is `type='kvm'`. The virt-launcher pod and its PSS dry-run were taken from a
golden timing workspace ([`option-a/kv-pod-facts.sh`](option-a/kv-pod-facts.sh)):
`restricted` rejects it (no `seccompProfile` on `guest-console-log` and
`compute`), `baseline` and `privileged` admit it, the same as on EKS
([`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)). CDI used
`cloneType: csi-clone` for the root DataVolume
([`option-a/clone-type.json`](option-a/clone-type.json)); the clone itself
took about 18 s from the target PVC to `CloneSucceeded`
([`option-a/clone-events.txt`](option-a/clone-events.txt)).

## Level 4

Template [`level4/template/`](level4/template/): the EKS `kubevirt-golden`
template unchanged; the variables set `storage_class: hyperdisk-balanced`.
One workspace, `devcontainer_demo=true`, parameter defaults.

| # | Check | Result |
|---|---|---|
| | `coder ping` | relayed (DERP) |
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (start 18.5 s CLI, agent ready 51.2 s after start) |

## Startup timing (N=5, warm nodes)

`timing-l4.sh` (method as in [`../kata-nested-virt-gke/README.md`](../kata-nested-virt-gke/README.md)),
template `kubevirt-golden` with defaults (no dev container demo). Raw data
in [`level4/timing/`](level4/timing/). The plain baseline is the Kata timing
run's plain pod on the same cluster.

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kubevirt-golden | 76 / 79.8 | 50 / 52.0 |
| plain (same cluster) | 18 / 58.2 | 14 / 14 |

EKS (`../kubevirt-eks-nested-virt/level4/`): golden create 149 / 156 s
(snapshot clone of EBS), restart 26 / 36 s, against a 131 s cloud-image
baseline. On GKE the CSI clone of Hyperdisk makes golden create about half
the EKS time; restart is slower.
