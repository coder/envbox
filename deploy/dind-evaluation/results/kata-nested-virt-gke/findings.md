# Kata Containers VMM variants on GKE Standard with nested virtualization

The GKE run of the [EKS VMM variants](../kata-nested-virt-eks/findings.md):
upstream Kata with QEMU, Cloud Hypervisor and Dragonball on a GKE Standard
node pool with nested virtualization. Firecracker ran on the same cluster
and is in [`kata-firecracker-gke`](../kata-firecracker-gke/findings.md).

- **Run date:** 2026-12-14
- **Cluster:** a throwaway GKE Standard cluster, GKE 1.37.2-gke.1803000,
  zonal us-central1-a, Regular channel, private nodes with Cloud NAT and
  Dataplane V2 ([`cluster/up.sh`](cluster/up.sh)). Deleted after the run.
  - `nv` pool: 3 x `n4-standard-8`, `UBUNTU_CONTAINERD` (Ubuntu 24.04.5,
    kernel 6.8.0-1068-gke, containerd 2.4.1), created with
    `--enable-nested-virtualization`, 100 GB Hyperdisk Balanced boot disks.
    Kata, KubeVirt and the plain baseline ran here.
  - A system pool (1 x `e2-standard-4`, COS) for Coder and Postgres.
  - All volumes are Hyperdisk Balanced, because N4 takes no PD
    ([`cluster/storage-class-hyperdisk.yaml`](cluster/storage-class-hyperdisk.yaml)).
- **Kata:** kata-deploy 4.4.0, one release with the `qemu`, `clh`,
  `dragonball` and `fc` shims, installed only on the `nv` and `kata-fc`
  pools ([`cluster/kata-values.yaml`](cluster/kata-values.yaml)). It gives
  the RuntimeClasses `kata-qemu`, `kata-clh` and `kata-dragonball`. Kata
  uses the node's `/dev/kvm` directly.
- **Option A, the suite in a pod:** [`option-a/`](option-a/). A privileged
  `docker:29.9.2-dind` pod for each RuntimeClass, 4 vCPU and 8 GiB, with
  `/var/lib/docker` on a 30 GiB raw Block Hyperdisk formatted in the guest.
  `plain` is the same pod with no RuntimeClass (runc on an `nv` node).
  Command: `./run-suite.sh -k -c`, as root with `kubectl exec`.
- **Level 4, Coder workspaces:** Coder v2.39.6 by Helm over HTTP, behind a
  GKE `LoadBalancer` limited by source range, with the CLI on a workstation
  outside the cluster. Template in [`level4/template/`](level4/template/).
- **Tools:** Docker 29.9.2, kind v0.33.0, `@devcontainers/cli` 0.87.0.
- **Raw output:** per runtime in `option-a/<runtime>/` (`results.jsonl`,
  `security-shape.txt`, `vm-evidence.txt`, `pss-dryrun.txt`) and in
  `level4/<runtime>/`. The folder's [`README.md`](README.md) has the
  details. Addresses, hostnames, node names and project identifiers are
  redacted.

## Result

**All three VMMs pass 20 of 20 in a pod**, with the storage layout from
EKS (Docker's data on a raw block volume). Kata itself needed no new
workaround. kind needs the suite's `/dev/kmsg` workaround on every VMM, as
on EKS.

| Runtime | Option A | Sum of check times | Feature build | kind | Pod ready |
|---|---|---|---|---|---|
| QEMU (`kata-qemu`) | 20 of 20 | 96.2 s | 20.3 s | 52.5 s | 21 s |
| Cloud Hypervisor (`kata-clh`) | 20 of 20 | 95.1 s | 19.9 s | 53.8 s | 21 s |
| Dragonball (`kata-dragonball`) | 20 of 20 | 77.8 s | 16.4 s | 46.9 s | 26 s |
| Plain pod (runc) | 20 of 20 | 67.8 s | 14.6 s | 40.6 s (no workaround) | 16 s |

The guests report their VMMs in dmesg: `QEMU Standard PC (Q35 + ICH9, 2009)`,
`Cloud Hypervisor cloud-hypervisor` and `DRAGONBALL10`. All three use guest
kernel 6.18.62 with 5 vCPUs. The plain pod sees the node: kernel
6.8.0-1068-gke and DMI `Google Compute Engine`
([`option-a/<runtime>/vm-evidence.txt`](option-a/)).

## Level 4 run (2026-12-14)

The template is the EKS Level 4 Kata template with two GKE changes:

- A `plain_node_selector` variable for plain pods only, set to
  `workload=nested-virt`. The system pool is E2 and can't attach Hyperdisk.
  Kata pods get their node selector from the RuntimeClass.
- The pod annotation `karpenter.sh/do-not-disrupt` becomes
  `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`.

Docker's block volume is a persistent claim outside `start_count`, as on
EKS. One workspace per runtime, `devcontainer_demo=true`. The suite ran as
`TMPDIR=$HOME/tmp ./run-suite.sh -k -c`.

| # | Check | QEMU | Cloud Hypervisor | Dragonball |
|---|---|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 | pass, 20/20 | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass | pass | pass |
| 23 | `coder-port-forward` | pass | pass | pass |
| 24 | `restart-persistence` | pass (agent ready 39.2 s after start) | pass (44.0 s) | pass (31.9 s) |

`coder ping` was relayed through DERP for every runtime
([`level4/<runtime>/raw/ping.txt`](level4/)).

## Startup time (create to agent ready)

`timing-l4.sh`, the EKS method: N=5, warm nodes, agent ready from build
creation, from the Coder API. Create makes a new workspace each round (new
home and Docker Hyperdisk volumes). Restart is `coder stop` and then
`coder start` on one workspace. `plain` is the same template without Kata or
Docker, on an `nv` node. Raw data in [`level4/timing/`](level4/timing/).

| Runtime | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| kata-qemu | 30 / 30 s | 28 / 29.6 s |
| kata-clh | 29 / 30 s | 26 / 31.2 s |
| kata-dragonball | 28 / 28 s | 28 / 32.4 s |
| plain pod, no Docker | 18 / 58.2 s | 14 / 14 s |

- **The VMM barely matters for startup**, as on EKS: the three are within
  2 s of each other at p50 on create.
- At p50, Kata adds 10 to 12 s to create and 12 to 14 s to restart over the
  plain pod.
- The plain create p95 comes from a single outlier: one 68 s round, while
  the other four took 16 to 19 s.

## Setup findings

1. **The EKS storage layout works unchanged.** Docker's data is on a raw
   Block Hyperdisk, ext4 inside the guest, and the Docker socket is on a
   guest tmpfs. No VMM needed anything else.
2. **kata-deploy must stay off the other pools.** The values pin it to the
   `nv` and `kata-fc` pools by the `workload` label. The system pool is E2
   with no `/dev/kvm`, so the install Job fails there. The GKE Sandbox
   `microvm` pool has its own taint and runtime.
3. **The metadata NetworkPolicy blocked in-cluster DNS.** The namespaces
   carry a NetworkPolicy that blocks the metadata server
   ([`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml)). GKE
   Sandbox needs it, and it was applied to every runtime here. With
   Dataplane V2, an `ipBlock` with `except` matched only traffic leaving the
   cluster. So kube-dns, node-local DNS and Coder's in-cluster address were
   denied, and the first Option A pods crashlooped on `apk add`. The fixed
   policy also allows all pods and port 53.
4. **The private control plane needed authorized networks.** With private
   nodes on 1.37, the cluster came up with master authorized networks
   enabled and an empty list, so `kubectl` timed out from outside the VPC.
   `up.sh` now sets the workstation's address at create time.

## Security shape

Option A (root in the dind pod, from `option-a/<runtime>/security-shape.txt`)
has full capabilities, no seccomp filter, no user namespace and a writable
cgroup v2. In Level 4, the `dev` container runs as uid 1000 with no
effective capabilities. It has passwordless `sudo` to root with the default
capability set (`CapEff 00000000a80425fb`). `dockerd` is privileged in the
sidecar. In both cases it's all inside the Kata VM, which is the boundary.
There's no `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or `/dev/kmsg` in the
guest.

Cluster side:

- **Node changes:** a node pool created with nested virtualization (it can
  only be set on a new pool), and kata-deploy's privileged install Job,
  which installs Kata and edits containerd's config. The nodes run Ubuntu,
  because kata-deploy writes under `/opt` and COS has a read-only root.
  Tier C.
- **Pod Security:** `restricted` and `baseline` reject the pod because of
  `privileged: true`, and `privileged` admits it
  ([`option-a/<runtime>/pss-dryrun.txt`](option-a/)). The same as EKS.
- **No operators** beyond kata-deploy's install Job.

## Compared with EKS

| | GKE (this run) | EKS ([`kata-nested-virt-eks`](../kata-nested-virt-eks/findings.md)) |
|---|---|---|
| Option A, QEMU | 20/20, 96.2 s | 20/20, 73.0 s |
| Option A, Cloud Hypervisor | 20/20, 95.1 s | 20/20, 78.5 s |
| Option A, Dragonball | 20/20, 77.8 s | 20/20, 59.4 s |
| Level 4 | 21 to 24 pass for each VMM | 21 to 24 pass for each VMM |
| Create p50, Kata | 28 to 30 s | 17 to 18 s |
| Restart p50, Kata | 26 to 28 s | 12 to 19 s |
| Plain pod create / restart p50 | 18 / 14 s | 12 / 4 s |

- **The result is the same on both clouds.** Every VMM passes Levels 1 to 4
  with the same template shape and the same storage layout.
- The suite's total is 17 to 23 s higher on GKE for each VMM. The nodes
  differ (`n4-standard-8` on Ubuntu against `c8i.2xlarge` on Amazon Linux),
  so this doesn't isolate the VMM.
- Startup is slower on GKE for Kata and for the plain pod. Attaching
  Hyperdisk adds to both create and restart.
- GKE needs the nested virtualization flag on a new node pool, where EKS
  needs it in the launch template. Both are Tier C.

## Not measured

- Cold-node startup, and more than five samples.
- Kata on COS nodes.
- Air-gapped installation on GKE.
