# KubeVirt on EKS nested-virt nodes

Each workspace is a full Ubuntu VM managed by KubeVirt, with Docker, the
Coder agent and the user's files inside it. This is the problem doc's Q1
proposal. It runs David's October prototype template
(`coder/coder@3bc67175:examples/templates/x/kubevirt-workspace/`), which
booted but never connected an agent because its lab had no hardware KVM.

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 cluster in us-east-2
  ([`cluster/cluster.tmpl.yaml`](cluster/cluster.tmpl.yaml)), shared with
  the [Kata Firecracker run](../kata-firecracker-eks/findings.md). VMs ran
  on the `nested-virt` group: 2 × `c8i.2xlarge` with
  `NestedVirtualization=enabled`, 100 GB disks
  ([`cluster/lt-nested-virt.json`](cluster/lt-nested-virt.json)), Amazon
  Linux 2023, EBS CSI through pod identity. Deleted after the run.
- **KubeVirt v1.10.0 and CDI v1.67.0**, the current releases (the prototype
  pinned 1.9.1 and 1.66.1). VM workloads and CDI importers are pinned to
  `nested-virt` ([`cluster/kubevirt-cr.core-872.yaml`](cluster/kubevirt-cr.core-872.yaml),
  [`cluster/cdi-cr.core-872.yaml`](cluster/cdi-cr.core-872.yaml)). Both were
  `Available` 88 s after the CRs were applied.
- **Coder:** v2.39.6 in the cluster, with an in-cluster access URL. The
  provisioner's permissions are the prototype's, bound to coderd's service
  account ([`coder/provisioner-rbac.yaml`](coder/provisioner-rbac.yaml)).
- **Template:** [`coder/template/`](coder/template/), the prototype with two
  changes: a 40 GiB disk default (room for kind), and `kubeconfig_path`
  defaulting to `""` (see Workarounds). Ubuntu 24.04 cloud image
  release-20261017, checked by CDI against its sha256. Workspaces were 4
  vCPU and 8 GiB on `coder-gp3` EBS.
- **Command:** `./run-suite.sh -k -c -o results/kubevirt-eks-nested-virt`,
  run as `coder` in the VM through `coder ssh` from a toolbox pod in the
  cluster ([`coder/toolbox.yaml`](coder/toolbox.yaml)).
- **Tools (guest):** Ubuntu 24.04.5, kernel 6.8.0-147, Docker 29.1.3,
  Compose 2.40.3 and Buildx 0.30.1 from the Ubuntu archive (installed by the
  template's cloud-init), kind v0.33.0, `@devcontainers/cli` 0.87.0.
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt), [`guest.txt`](guest.txt),
  [`virsh-domain.txt`](virsh-domain.txt), [`pss-dryrun.txt`](pss-dryrun.txt)

## Result

**All 20 checks passed, with no workarounds.** kind needs no `/dev/kmsg`
fix, the same as on the plain EC2 VM. **The Coder agent connects**, which
the October prototype never did.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | first `docker run`, 4.5 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 0.9 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 43.7 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 1.0 s |
| `devcontainer-feature-build` | 18.5 s |
| `devcontainer-compose` | 1.4 s |
| `kind-create-cluster` | 43.7 s |

## Hardware KVM evidence

- `virsh dumpxml` in the launcher's `compute` container:
  `<domain type='kvm'>`, `/usr/libexec/qemu-kvm`, 4 vCPUs, 8 GiB, and the
  `host-model` CPU resolved to `GraniteRapids`
  ([`virsh-domain.txt`](virsh-domain.txt)).
- In the guest, `systemd-detect-virt` is `kvm` and DMI reports KubeVirt
  ([`guest.txt`](guest.txt)).
- The guest also has `/dev/kvm`: the CPU model passes virtualization
  through, so a workspace could run its own VMs. That wasn't tested.

## Startup

From build creation to agent Ready. The template's blocking startup script
checks `docker info`, so Ready includes Docker. Raw data and scripts are in
[`coder/`](coder/).

| Workspace | What's measured | N | Ready p50 | Ready p95 |
|---|---|---|---|---|
| KubeVirt | cold create (CDI imports the image, cloud-init installs Docker) | 3 | 131 s | 134.6 s |
| KubeVirt | stop and start (root disk kept) | 3 | 29 s | 29.9 s |
| Plain pod, no Docker | create, warm node | 5 | 14 s | 21.2 s |

- **Create is slow because of the per-workspace image import.** The first
  workspace's timeline ([`coder/first-create-timeline.txt`](coder/first-create-timeline.txt)):
  the CDI import finished at 102 s (the importer restarted once), the VM was
  running at 106 s, and the agent was ready at 174 s after cloud-init
  installed Docker from the archive. Later creates took 125 to 135 s.
- **Restart is about 15 s slower than a plain pod create:** a VM boot with
  everything already on disk.
- Not tested: cloning a golden, pre-provisioned DataVolume (a CDI smart
  clone or snapshot) instead of importing and installing on every create.
  It should remove most of the create time.

## Security shape

Inside the VM, from [`security-shape.txt`](security-shape.txt):

- `coder` is uid 1000 with passwordless sudo and the `docker` group, so it's
  root in the VM, like the plain EC2 VM. No seccomp on the user's shell, no
  user namespace. `dockerd` runs as root with its default seccomp profile.
- `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` and `/dev/kmsg` all exist.
- **The VM is the boundary**: its own kernel, and its own disk (the root
  disk holds `/home/coder` and `/var/lib/docker`).

Cluster side:

- **The workspace pod (`virt-launcher`) passes Pod Security `baseline`**
  ([`pss-dryrun.txt`](pss-dryrun.txt)). It runs as uid 107, non-root, with
  all capabilities dropped except `NET_BIND_SERVICE`, and no privilege
  escalation. `restricted` rejects it only because it sets no seccomp
  profile. KubeVirt can set one (its `seccompConfiguration`), which wasn't
  tried here.
- The privilege moves into KubeVirt itself: `virt-handler` is a
  `privileged` DaemonSet on every VM node, and the operator, `virt-api`,
  `virt-controller` and CDI are cluster-wide components. Platform and
  security teams must approve those.
- Nodes need hardware virtualization: bare metal or nested virtualization
  (`c8i`, `m8i`, `r8i` on AWS). Tier C.
- The prototype adds no NetworkPolicy, metadata-service filtering or
  admission policy on volume references.

## Workarounds and shortcuts

- **KubeVirt 1.10 requires a control-plane node for `virt-operator`.** Its
  Deployment's required node affinity matches only
  `node-role.kubernetes.io/control-plane` or `master`, which EKS doesn't
  have, so the operator stays Pending. [`cluster/patch-operator.py`](cluster/patch-operator.py)
  removes that requirement and keeps the preferred affinity. The CRD is also
  larger than client-side `kubectl apply` allows, so it needs
  `--server-side`. The prototype used kind, which has a control-plane node.
- **The prototype's `kubeconfig_path` variable had a `null` default.** Coder
  treats that as a required variable, so `coder templates push` waits for
  input. Now it defaults to `""`, mapped to `null` in the provider.
- `infra` placement is set explicitly in the KubeVirt CR.
- The suite's kind and Node.js were installed in the VM at run time.

## Cost

- The same `c8i.2xlarge` nested-virt nodes as Kata (USD 0.375 an hour each
  in us-east-2). Each VM reserves its full memory on the node, plus
  KubeVirt's per-VM overhead.
- A root disk per workspace (40 GiB here), billed while it's stopped.

## Not measured

- Golden-image cloning, and a cold node.
- Live migration, node drain and upgrades of KubeVirt.
- The Dev Containers sub-agent.
- GKE (nested virtualization exists there, but wasn't tested).
- Air-gapped installation (CDI would need a mirrored image).

## Level 4 run (2026-12-11)

Run against our own Coder v2.39.6 over HTTP, behind a load balancer limited
by source IP, with the `coder` CLI on a workstation outside the cluster. The
template is `kubevirt-golden`: each workspace clones a pre-built golden
DataVolume (Docker, the devcontainer CLI and Node preinstalled) instead of
importing a cloud image and installing at boot. Details, raw output and the
template diff are in [`level4/`](level4/README.md).

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (agent ready 75 s after start) |

`coder ping` was relayed through DERP.

Startup (N=5, warm nodes, agent ready from build creation):

| Workspace | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| kubevirt-golden | 149 / 156 s | 26 / 36 s |
| plain pod, no Docker | 14 / 15.8 s | 4 / 4.8 s |
| KubeVirt cloud image (earlier run, N=3) | 131 / 134.6 s | 29 / 29.9 s |

- **The golden image is slower to create, not faster.** CDI uses a snapshot
  clone on EBS: it takes a fresh EBS snapshot of the golden disk and restores
  a new volume for every workspace. The first clone took 358 s, about 290 s
  of it the clone. Building the golden image took 2.5 minutes.
- A faster create needs a different clone path, for example a storage class
  with fast volume cloning or a pool of pre-cloned volumes. Not tested.
