# Kata Containers with Firecracker on GKE Standard nested-virt nodes

The GKE run of the [EKS Firecracker run](../kata-firecracker-eks/findings.md).
Firecracker has no filesystem sharing, so the container image reaches the
guest as a block device through containerd's devmapper snapshotter, which
needs a thin pool on the node. QEMU, Cloud Hypervisor and Dragonball ran on
the same cluster and are in
[`kata-nested-virt-gke`](../kata-nested-virt-gke/findings.md).

- **Run date:** 2026-12-14
- **Cluster:** the throwaway GKE Standard cluster of the
  [VMM variants run](../kata-nested-virt-gke/findings.md), GKE
  1.37.2-gke.1803000, zonal us-central1-a, Dataplane V2, private nodes
  ([`cluster/up.sh`](cluster/up.sh)). Deleted after the run.
- **Node:** a dedicated `kata-fc` pool of 1 x `n4-standard-8`,
  `UBUNTU_CONTAINERD` (Ubuntu 24.04.5, kernel 6.8.0-1068-gke, containerd
  2.4.1), nested virtualization, a 200 GB Hyperdisk Balanced boot disk. It
  was tainted `workload=kata-fc:NoSchedule` at creation.
- **Node prep:** GKE has no user data or NodeConfig hook, so a privileged
  DaemonSet does what the EKS launch template did
  ([`cluster/kata-fc-prep.yaml`](cluster/kata-fc-prep.yaml)):
  - it installs the EKS `devmapper-pool.sh` unchanged, as a systemd unit
    ordered before containerd. That builds a loop-backed thin pool from
    sparse files (60 GiB data, 6 GiB metadata);
  - it appends the devmapper snapshotter table to
    `/etc/containerd/config.toml` and restarts containerd.

  It worked on the first try: `ctr plugins ls` showed devmapper `ok`. GKE
  didn't rewrite `config.toml` during the run, which had a 3-day
  `no_upgrades` maintenance exclusion.
- **Kata:** kata-deploy 4.4.0, one release with the `qemu`, `clh`,
  `dragonball` and `fc` shims
  ([`cluster/kata-values.yaml`](cluster/kata-values.yaml)). The `kata-fc`
  RuntimeClass selects `workload=kata-fc` and tolerates the taint.
- **Pod (Option A):** [`option-a/suite-pod.yaml`](option-a/suite-pod.yaml),
  the same as the other Kata VMMs: privileged `docker:29.9.2-dind`,
  `/var/lib/docker` on a raw Block Hyperdisk formatted in the guest, 4 vCPU
  and 8 GiB.
- **Command:** `./run-suite.sh -k -c`, as root in the pod.
- **Tools:** Docker 29.9.2, kind v0.33.0, `@devcontainers/cli` 0.87.0.
- **Raw output:** [`option-a/results.jsonl`](option-a/results.jsonl),
  [`option-a/security-shape.txt`](option-a/security-shape.txt),
  [`option-a/vm-evidence.txt`](option-a/vm-evidence.txt),
  [`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt), and
  [`level4/`](level4/). Addresses, hostnames, node names and project
  identifiers are redacted.

## Result

All 20 checks passed, the same as on EKS and the same as the other Kata
VMMs on GKE. The sum of check times is 62.8 s. kind needed the suite's
`/dev/kmsg` workaround. The dev container checks took 1.5 s (image), 14.3 s
(Feature build) and 1.8 s (Compose).

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 1.7 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 0.5 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 38.8 s |

The pod was Ready in 24 s, after the layer re-fetch below. The guest has
kernel 6.18.62, 5 vCPUs and `Hypervisor detected: KVM` in dmesg, with no
DMI ([`option-a/vm-evidence.txt`](option-a/vm-evidence.txt)).

## Level 4 run (2026-12-14)

The template is the same GKE Kata template as the other VMMs
([`level4/template/main.tf`](level4/template/main.tf)), with
`runtime=kata-fc` and `devcontainer_demo=true`.

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | fail, 18/20 (`devcontainer-up-image`, `devcontainer-feature-build`) |
| 22 | `devcontainer-subagent` | fail (the `demo` dev container goes to `error`, exit status 1) |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (agent ready 25.0 s after start) |

- **Fails by design with a dind sidecar, as on EKS.** Firecracker has no
  shared filesystem, so Kata copies each filesystem volume into each
  container. The `dev` and `dind` containers see separate copies of
  `/home/coder`, so dev container bind-mount sources never exist for the
  daemon.
- The agent's lifecycle ends in `start_error`, because its startup script
  can't bring up the demo dev container. This matches EKS.
- The in-pod run (suite and `dockerd` in one container) passed 20 of 20,
  so the Level 4 total doesn't match it.
- `coder ping` was relayed through DERP.

## Startup time (create to agent ready)

From the shared Kata timing run: N=5, warm node, agent ready from build
creation. Raw data and the method are in
[`../kata-nested-virt-gke/level4/timing/`](../kata-nested-virt-gke/level4/timing/)
(rows `kata_fc` and `plain`).

| Runtime | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| kata-fc | 28 / 70.4 s | 24 / 27.6 s |
| plain pod, no Docker | 18 / 58.2 s | 14 / 14 s |
| kata-qemu (same run) | 30 / 30 s | 28 / 29.6 s |

- The kata-fc create p95 comes from a single outlier: one 81 s round, while
  the other four took 26 to 28 s. The plain p95 is also one outlier (68 s).
- At p50, Firecracker is 2 s faster than QEMU on create and 4 s faster on
  restart.
- Every round reached `ready`. The timing template has no dev container
  demo, so `start_error` doesn't apply.

## Security shape

Inside the guest, from [`option-a/security-shape.txt`](option-a/security-shape.txt):

- Root with full capabilities, no seccomp filter, no user namespace, and a
  privileged `dockerd`, all scoped to the pod's own guest kernel. The VM is
  the boundary, as with the other Kata VMMs.
- cgroup v2 writable. No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or
  `/dev/kmsg`.
- In Level 4, the `dev` container is uid 1000 with no effective
  capabilities and passwordless `sudo` to the default capability set
  ([`level4/security-shape.txt`](level4/security-shape.txt)).

Cluster side:

- **Pod Security rejects the pod at `restricted` and `baseline`** because of
  `privileged: true`, and `privileged` admits it
  ([`option-a/pss-dryrun.txt`](option-a/pss-dryrun.txt)).
- **Node changes:** nested virtualization on a new pool, a privileged prep
  DaemonSet that builds the thin pool and edits containerd's config, and
  kata-deploy's privileged install Job. That's more node work than the other
  VMMs, which need only kata-deploy. Tier C.

## Workarounds and shortcuts

- **Images already on the node don't start under `kata-fc`.** GKE's
  containerd config has `discard_unpacked_layers = true`, as EKS's does.
  kubelet's first pull of an image keeps no compressed layers, and the
  devmapper unpack then fails with `failed to extract layer ... to
  devmapper`. [`cluster/fc-nodeshell.yaml`](cluster/fc-nodeshell.yaml) runs
  `ctr -n k8s.io content fetch` for the images used (enterprise-base,
  `docker:29.9.2-dind`, busybox) after their first pull. The pool is
  dedicated and tainted so other pods stay off it.
- **The prep DaemonSet edits a file GKE owns.** A node repair, upgrade or
  reboot may rewrite `config.toml`. The DaemonSet adds the table again on
  its next start, but that wasn't exercised here.
- The loop-backed thin pool is a test shortcut. Production would use a
  separate disk for the pool.

## Compared with EKS

| | GKE (this run) | EKS ([`kata-firecracker-eks`](../kata-firecracker-eks/findings.md)) |
|---|---|---|
| Option A | 20/20, 62.8 s | 20/20, 54.9 s |
| Level 4 | 23 and 24 pass; 21 (18/20) and 22 fail by design | the same |
| Create p50 / p95 | 28 / 70.4 s | 19 / 20 s |
| Restart p50 / p95 | 24 / 27.6 s | 11 / 12 s |
| Node prep | privileged DaemonSet, edits `config.toml` | launch template user data and NodeConfig |

- **The same result on both clouds**, for the same reason: no shared
  filesystem between the `dev` and `dind` containers.
- The same image gotcha on both: each cloud's containerd discards unpacked
  layers, so images need a re-fetch.
- The thin pool setup is less durable on GKE. EKS regenerates its config
  from the NodeConfig on every boot. On GKE the DaemonSet patches a file
  that GKE may replace.
- Startup is slower on GKE, as for the other Kata VMMs: Hyperdisk attach
  adds to create and restart.

## Not measured

- Cold-node startup.
- Thin pool sizing and behavior when it fills.
- Whether a GKE node upgrade or repair keeps the snapshotter config.
- Docker in the same container as the agent, which would avoid the shared
  filesystem problem.
