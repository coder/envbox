# Kata Containers with Firecracker on EKS nested-virt nodes

The one Kata VMM left out of the [QEMU, Cloud Hypervisor and Dragonball
run](../kata-nested-virt-eks/findings.md): Firecracker. It has no filesystem
sharing, so the container image reaches the guest as a block device through
containerd's devmapper snapshotter, which needs a thin pool on every node.

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 cluster in us-east-2, shared with the
  [KubeVirt run](../kubevirt-eks-nested-virt/findings.md)
  ([`cluster/cluster.tmpl.yaml`](cluster/cluster.tmpl.yaml), launch template
  data in [`cluster/launch-template-data.json`](cluster/launch-template-data.json)).
  Deleted after the run.
- **Node:** one `c8i.2xlarge` with `NestedVirtualization=enabled`, Amazon
  Linux 2023.12.20261204, kernel 6.18.65, labeled `workload=kata-fc`. Its
  launch template user data ([`cluster/kata-fc-userdata.mime`](cluster/kata-fc-userdata.mime))
  has two parts:
  - a NodeConfig that adds the devmapper snapshotter to containerd
    (`pool_name=devpool`, `base_image_size=10GB`). nodeadm regenerates
    `/etc/containerd/config.toml` on every boot, so it can't be edited in
    place;
  - a script that installs [`devmapper-pool.sh`](cluster/devmapper-pool.sh)
    and a unit ordered before containerd. It builds a loop-backed thin pool
    from sparse files (60 GB data, 6 GB metadata) and reloads it on reboot.

  `ctr plugins ls` reported devmapper `ok` on the first boot; the pool came
  up 1 s before containerd.
- **Kata:** kata-deploy 4.4.0 with [`cluster/kata-fc-values.yaml`](cluster/kata-fc-values.yaml):
  the chart's `try-kata-fc.values.yaml` (only the `fc` shim, devmapper
  snapshotter) plus `nodeSelector: workload=kata-fc`. RuntimeClass
  `kata-fc`, pod overhead 250m CPU and 130 MiB.
- **Pod (Option A):** [`option-a/suite-pod.yaml`](option-a/suite-pod.yaml),
  the same as the other Kata VMMs: privileged `docker:29.9.2-dind`,
  `/var/lib/docker` on a raw EBS block volume formatted in the guest,
  4 vCPU and 8 GiB.
- **Command:** `./run-suite.sh -k -c -o results/kata-fc`, as root in the pod.
- **Tools:** Docker 29.9.2, kind v0.33.0, `@devcontainers/cli` 0.87.0.
- **Raw output:** [`option-a/results.jsonl`](option-a/results.jsonl),
  [`option-a/security-shape.txt`](option-a/security-shape.txt),
  [`option-a/vm-evidence.txt`](option-a/vm-evidence.txt),
  [`option-b/guest-evidence.txt`](option-b/guest-evidence.txt),
  [`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)

## Result

All 20 checks passed, the same as QEMU, Cloud Hypervisor and Dragonball.
kind needed the suite's `/dev/kmsg` workaround, as on every Kata VMM. The
dev container checks took 1.1 s (image), 11.7 s (Feature build) and 1.4 s
(Compose).

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 1.2 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 0.4 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 35.8 s |

## Firecracker evidence

- The guest kernel command line has `pci=off acpi=off` and a list of
  `virtio_mmio.device=4K@0xc000…` entries: Firecracker's virtio-MMIO
  devices, with no PCI bus.
- No `/sys/class/dmi` and no ACPI in the guest. dmesg: `Hypervisor
  detected: KVM`, `virtio-mmio: Registering device`.
- On the node, a `/firecracker --id …` process runs for the pod.
- Guest kernel 6.18.62, uptime 22.8 s right after the workspace started.

## Startup

Option B: Coder v2.39.6 workspaces with the Kata template from the
[VMM variants run](../kata-nested-virt-eks/findings.md), plus a `kata-fc`
runtime option ([`option-b/main.tf`](option-b/main.tf)). Warm node, N=5,
alternating with a plain pod, from build creation to agent Ready (Docker
answering inside):

| Workspace | Ready p50 | Ready p95 |
|---|---|---|
| Kata with Firecracker | 15 s | 18.8 s |
| Plain pod, no Docker | 14 s | 21.2 s |
| Kata with QEMU (earlier run, other cluster) | 19 s | 19.8 s |

Firecracker starts about as fast as a plain pod here, and about 4 s faster
than QEMU. The plain round-1 outlier (23 s) is the first pull of the
workspace image onto a node.

The Option A pod's own time to Ready (561 s) isn't a startup number: it
includes the image unpack failure below and the time to fix it.

## Security shape

Inside the guest, from [`option-a/security-shape.txt`](option-a/security-shape.txt):

- Root with full capabilities, no seccomp filter, no user namespace, and a
  privileged `dockerd`, all scoped to the pod's own guest kernel. The VM is
  the boundary, as with the other Kata VMMs.
- cgroup v2 writable. No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or
  `/dev/kmsg`.

Cluster side:

- **Pod Security rejects the pod at `restricted` and `baseline`** because of
  `privileged: true` ([`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)).
  Same policy question as every Kata option.
- **Node changes:** nested virtualization (or bare metal), a devmapper thin
  pool and a containerd snapshotter config, plus kata-deploy's privileged
  install jobs. That's more node work than the other VMMs, which need only
  kata-deploy. Tier C.
- Firecracker has a smaller device model than QEMU (no PCI, no ACPI, no
  BIOS), so less VMM code is exposed to the guest.

## Workarounds and shortcuts

- **Images already on the node don't start under `kata-fc`.** EKS's
  containerd sets `discard_unpacked_layers = true`. kubelet pulled
  `docker:dind`, containerd unpacked it for the default overlayfs
  snapshotter and dropped the compressed layers. Creating the container then
  needs the image in devmapper, and fails: `failed to extract layer … to
  devmapper … content digest … not found`. Re-fetching the blobs on the node
  (`ctr -n k8s.io content fetch <image>`) fixed it for the images in this
  run. The durable fix is `discard_unpacked_layers = false` in the node's
  NodeConfig, at the cost of disk space. That isn't tested here. Mixing
  `kata-fc` and ordinary pods on one node makes this likely, so a
  Firecracker node group should be dedicated.
- The loop-backed thin pool is a test shortcut. Production would use a real
  block device (an extra EBS volume or instance store) for the pool.
- The suite's tools were installed at run time.

## Not measured

- Restart (stop and start) timing and a cold node.
- Thin pool sizing and behavior when it fills (the pool here is 60 GB
  sparse, shared by every container image on the node).
- The Dev Containers sub-agent.
- Air-gapped installation.

## Level 4 run (2026-12-11)

Same cluster and Coder setup as the [QEMU, Cloud Hypervisor and Dragonball
Level 4 run](../kata-nested-virt-eks/level4/README.md), with a dedicated
`kata-fc` node. Details and raw output are in [`level4/`](level4/README.md).

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | fail, 18/20 (`devcontainer-up-image`, `devcontainer-feature-build`) |
| 22 | `devcontainer-subagent` | fail (the `demo` dev container goes to `error`) |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (Docker's block volume is kept) |

- **Fails by design with a dind sidecar.** Firecracker has no shared
  filesystem, so Kata copies each filesystem volume into a separate tmpfs per
  container. `/home/coder` in the workspace container and in the `dind`
  sidecar are different 2 GiB tmpfs mounts, so a file written in one is
  missing in the other. Dev container bind mounts fail, and home writes never
  reach the EBS volume, so home doesn't persist. Docker in the same container
  as the agent would avoid this; not tested.
- The in-pod run (suite and `dockerd` in one container) passed 20 of 20, so
  the Level 4 total doesn't match it.
- The node still needs the layer re-fetch workaround: EKS containerd
  discards unpacked layers, so each image pulled for the workspace has to be
  fetched again with `ctr content fetch` before Firecracker can use it. The
  node was tainted so other pods stay off it.
- In the Level 4 run the agent took about 48 minutes to connect; the cause
  wasn't isolated. The timing rounds below were normal.

Startup with the persistent template (N=5, warm node): create p50 19 s /
p95 20 s, restart 11 / 12 s, against a plain pod at 12 / 15.6 s and
4 / 5.6 s. The earlier ephemeral-volume run measured create p50 15 s.
