# Kata on nested-virt GKE Standard (QEMU, Cloud Hypervisor, Dragonball)

- **Run date:** 2026-12-14
- **Cluster:** throwaway GKE Standard, zonal us-central1-a, Regular channel,
  **GKE 1.37.2-gke.1803000**, private nodes with Cloud NAT, Dataplane V2.
  Script: [`cluster/up.sh`](cluster/up.sh). Deleted after the run.
  - `nv` pool: 3 x **`n4-standard-8`**, image **`UBUNTU_CONTAINERD`** (Ubuntu
    24.04.5 LTS, kernel 6.8.0-1068-gke, containerd 2.4.1),
    `--enable-nested-virtualization`, 100 GB Hyperdisk Balanced boot disks.
    Kata, KubeVirt and plain pods ran here.
  - System pool: 1 x `e2-standard-4` (COS) for Coder and Postgres.
  - All volumes are **Hyperdisk Balanced** (N4 takes no PD):
    [`cluster/storage-class-hyperdisk.yaml`](cluster/storage-class-hyperdisk.yaml).
- **Kata:** kata-deploy 4.4.0, one release with the `qemu`, `clh`,
  `dragonball` and `fc` shims, installed on the `nv` and `kata-fc` pools only
  ([`cluster/kata-values.yaml`](cluster/kata-values.yaml)). Firecracker is in
  [`../kata-firecracker-gke/`](../kata-firecracker-gke/).
- **Coder (Level 4):** our own Coder v2.39.6 (Helm chart 2.39.6) over
  **HTTP**, behind a GKE `LoadBalancer` Service whose
  `spec.loadBalancerSourceRanges` allow only the test workstation, the
  cluster's NAT IP and the cluster's node and pod ranges. CLI v2.39.6 on a
  workstation outside the cluster.
- **Namespaces** with workspaces and suite pods carry a NetworkPolicy that
  blocks the metadata server ([`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml)),
  needed for GKE Sandbox and applied to every runtime here. With Dataplane V2,
  an `ipBlock` with `except` alone also blocked in-cluster DNS, so the policy
  allows all pods and port 53 explicitly.
- Addresses, hostnames, node names and project identifiers are redacted.

## Option A: suite in a privileged `docker:dind` pod

[`option-a/run-a.sh`](option-a/run-a.sh) with
[`option-a/suite-pod.tmpl.yaml`](option-a/suite-pod.tmpl.yaml): Docker
29.9.2-dind, 4 vCPU / 8 GiB, `/var/lib/docker` on a 30 GiB raw Block
Hyperdisk formatted inside the guest. Command: `./run-suite.sh -k -c`.
`plain` is the same pod without a RuntimeClass (runc on an `nv` node).

| Runtime | Checks | Sum of check times | Pod ready | EKS (kata-nested-virt-eks/option-a) |
|---|---|---|---|---|
| kata-qemu | 20/20 | 96.2 s | 21 s | 20/20, 73.0 s |
| kata-clh | 20/20 | 95.1 s | 21 s | 20/20, 78.5 s |
| kata-dragonball | 20/20 | 77.8 s | 26 s | 20/20, 59.4 s |
| plain (runc) | 20/20 | 67.8 s | n/a | n/a |

PSS dry-run ([`option-a/<runtime>/pss-dryrun.txt`](option-a/)): `restricted`
and `baseline` reject the pod (privileged), `privileged` admits it.

## Level 4: Coder workspace (checks 21 to 24)

Template [`level4/template/main.tf`](level4/template/main.tf): the EKS Level 4
Kata template (`../kata-nested-virt-eks/level4/`) with two GKE changes:

- `plain_node_selector` variable (`key=value`), applied to plain pods only,
  set to `workload=nested-virt` (the system pool is E2 and can't attach
  Hyperdisk). Kata pods get their selector from the RuntimeClass.
- The pod annotation `karpenter.sh/do-not-disrupt` becomes
  `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`.

Docker's Block volume stays a persistent claim outside `start_count`. One
workspace per runtime, `devcontainer_demo=true`, deleted after the run.
Driver `level4.sh`, suite as `TMPDIR=$HOME/tmp ./run-suite.sh -k -c`.

| # | Check | QEMU | Cloud Hypervisor | Dragonball |
|---|---|---|---|---|
| | `coder ping` | relayed (DERP) | relayed | relayed |
| 21 | `coder-ssh-suite` | pass, 20/20 | pass, 20/20 | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass | pass | pass |
| 23 | `coder-port-forward` | pass | pass | pass |
| 24 | `restart-persistence` | pass (ready 39.2 s after start) | pass (44.0 s) | pass (31.9 s) |

Raw output per runtime in `level4/<runtime>/` (`level4.jsonl`, `summary.txt`,
the suite's `results.jsonl`, every step in `raw/`).

## Startup timing (N=5, warm nodes)

`timing-l4.sh` (EKS method): `ready_s` = build created to agent ready, from
the Coder API. Create: a new workspace each round (new home and Docker
Hyperdisk volumes), deleted after. Restart: `coder stop` then `coder start`
on one workspace. `plain` is the same template without Kata or Docker, on an
`nv` node of the same cluster. Raw data in [`level4/timing/`](level4/timing/)
(Firecracker's rows are there too).

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kata-qemu | 30 / 30 | 28 / 29.6 |
| kata-clh | 29 / 30 | 26 / 31.2 |
| kata-dragonball | 28 / 28 | 28 / 32.4 |
| plain | 18 / 58.2 | 14 / 14 |

The plain create p95 comes from one 68 s round (the other four took 16 to
19 s). EKS (`../kata-nested-virt-eks/level4/`): Kata create 17 to 18 s,
restart 12 to 19 s, plain 12 / 4 s; Hyperdisk attach on GKE adds to both.
