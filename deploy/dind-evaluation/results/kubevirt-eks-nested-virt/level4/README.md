# KubeVirt (golden image) on nested-virt EKS: Level 4

- **Run date:** 2026-12-11
- **Cluster:** throwaway EKS 1.36, managed node group `nested-virt`
  3 x `c8i.2xlarge` (`NestedVirtualization=enabled`), the same cluster as
  [`../../kata-nested-virt-eks/level4/`](../../kata-nested-virt-eks/level4/).
  KubeVirt v1.10.0 (virt-operator patched as in [`../cluster/`](../cluster/)),
  CDI v1.67.0, EKS snapshot-controller add-on with an EBS CSI
  `VolumeSnapshotClass`.
- **Coder:** our own Coder v2.39.6 over **HTTP** behind a Classic Load
  Balancer limited by source IP (workstation and the cluster NAT gateway);
  CLI v2.39.6 on a workstation outside the cluster.
- **Workspace:** one, template `kubevirt-golden`, `devcontainer_demo=true`
  and parameter defaults (2 vCPU, 4 GiB, 40 GiB root disk), deleted after.
- **Driver:** `level4.sh`, suite run as `TMPDIR=$HOME/tmp` (no effect here:
  Docker runs in the VM, so bind mounts were never split across containers).
- **Raw output:** [`level4.jsonl`](level4.jsonl), [`summary.txt`](summary.txt),
  [`results.jsonl`](results.jsonl), [`security-shape.txt`](security-shape.txt),
  [`raw/`](raw/). Timing in [`timing/`](timing/).

## Golden image and template diff

- [`golden-image/golden.yaml`](golden-image/golden.yaml): CDI imports the
  Ubuntu 24.04 cloud image (sha256-checked) into a 40 GiB DataVolume in an
  admin namespace; a one-off VM installs Docker (Ubuntu `docker.io`
  29.1.3), Node.js v22.23.5 and `@devcontainers/cli` 0.87.0, cleans
  cloud-init state and the machine ID, trims and powers off.
  [`golden-rbac.yaml`](golden-image/golden-rbac.yaml) lets the provisioner
  clone it; [`snapshot-class.yaml`](golden-image/snapshot-class.yaml) enables
  CDI's snapshot ("smart") clone. Import plus build took 2.5 min.
- [`template/`](template/), diff against the earlier run's template in
  [`template.diff`](template.diff): the root disk is a CDI clone of the
  golden DataVolume instead of a per-workspace image import (minimum 40
  GiB), the tools aren't installed at first boot, and a
  `devcontainer_demo` parameter adds a `coder_devcontainer`. The root disk
  is already outside `start_count`, and Docker's data is on it, so no
  change was needed for check 24.

## Result

| # | Check | Result | Detail |
|---|---|---|---|
| | `coder ping` | relayed | DERP over the load balancer |
| 21 | `coder-ssh-suite` | pass | 20 of 20 over `coder ssh`, user `coder`; matches the earlier run (20 of 20). |
| 22 | `devcontainer-subagent` | pass | `demo` dev container's sub-agent connected; `coder ssh <workspace>.demo` worked. |
| 23 | `coder-port-forward` | pass | nginx page through `coder port-forward --tcp`. |
| 24 | `restart-persistence` | pass | Image and named volume kept after stop and start; `coder start` 46 s (CLI), agent ready 75 s after start. |

## Startup timing (N=5, warm nodes)

`ready_s` = build created to agent ready (Coder API).

| | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kubevirt-golden | 149 / 156 | 26 / 36 |
| plain (Kata template, `runtime=plain`) | 14 / 15.8 | 4 / 4.8 |
| earlier KubeVirt, per-workspace cloud-image import (N=3) | 131 | 29 |

**The golden image didn't make cold create faster on EBS.** CDI chose a
snapshot clone (`cloneType: snapshot`): for every new workspace it takes an
EBS snapshot of the golden PVC and restores a new volume from it, which
takes about as long as the earlier per-workspace cloud-image import. The first clone
after the golden image was built took 358 s (about 290 s of it the clone);
later ones are in the table. What golden saves is the first-boot package installs; the clone is now
the bottleneck. Options not tested: a CSI clone (`cloneType: csi-clone`,
not supported by the EBS CSI driver), keeping a pool of pre-cloned
volumes, or a VolumeSnapshot taken once and used as the DataVolume source.
