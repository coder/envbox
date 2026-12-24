# Kata with Firecracker on nested-virt GKE Standard

- **Run date:** 2026-12-14
- **Cluster:** the same throwaway GKE Standard cluster as
  [`../kata-nested-virt-gke/`](../kata-nested-virt-gke/) (**GKE
  1.37.2-gke.1803000**, zonal us-central1-a, Dataplane V2, private nodes).
  One dedicated `kata-fc` pool: 1 x **`n4-standard-8`**, image
  **`UBUNTU_CONTAINERD`** (Ubuntu 24.04.5 LTS, kernel 6.8.0-1068-gke,
  containerd 2.4.1), nested virtualization, 200 GB Hyperdisk Balanced boot
  disk, tainted `workload=kata-fc:NoSchedule` at creation. Deleted after the
  run.
- **Node prep** (GKE has no user data hook): a privileged DaemonSet,
  [`cluster/kata-fc-prep.yaml`](cluster/kata-fc-prep.yaml), builds the
  loop-backed devmapper thin pool (60 GiB data, 6 GiB metadata, sparse; the
  EKS `devmapper-pool.sh`, as a systemd unit ordered before containerd) and
  appends the devmapper snapshotter table to `/etc/containerd/config.toml`,
  then restarts containerd. It worked on the first try: `ctr plugins ls`
  showed devmapper `ok`. GKE didn't rewrite `config.toml` during the run
  (a 3-day `no_upgrades` maintenance exclusion was set).
- **Kata:** kata-deploy 4.4.0 (one release with qemu, clh, dragonball, fc;
  [`cluster/kata-values.yaml`](cluster/kata-values.yaml)); the `kata-fc`
  RuntimeClass selects `workload=kata-fc` and was patched to tolerate the
  taint.
- **Known gotcha, same as EKS:** GKE's containerd config has
  `discard_unpacked_layers = true`, so kubelet's first pull of an image on
  the node keeps no compressed layers and the devmapper unpack fails with
  `failed to extract layer ... to devmapper`. Workaround:
  [`cluster/fc-nodeshell.yaml`](cluster/fc-nodeshell.yaml) runs
  `ctr -n k8s.io content fetch` for the images used (enterprise-base,
  docker:29.9.2-dind, busybox) after their first pull.
- **Coder (Level 4):** Coder v2.39.6 over **HTTP** behind a source-limited
  GKE `LoadBalancer`; CLI v2.39.6 outside the cluster.
- Addresses, hostnames, node names and project identifiers are redacted.

## Option A

[`option-a/`](option-a/): the suite in a privileged `docker:dind` pod with
`runtimeClassName: kata-fc` (pod and runner as in
`../kata-nested-virt-gke/option-a/`).

| Checks | Sum of check times | Pod ready | Guest kernel | EKS (kata-firecracker-eks/option-a) |
|---|---|---|---|---|
| 20/20 | 62.8 s | 24 s | 6.18.62 | 20/20, 54.9 s |

PSS dry-run: `restricted` and `baseline` reject (privileged), `privileged`
admits.

## Level 4

Template: [`level4/template/main.tf`](level4/template/main.tf), the same GKE
Kata template as the other runtimes (diff in
[`../kata-nested-virt-gke/README.md`](../kata-nested-virt-gke/README.md)),
`runtime=kata-fc`, `devcontainer_demo=true`.

| # | Check | Result |
|---|---|---|
| | `coder ping` | relayed (DERP) |
| 21 | `coder-ssh-suite` | **fail, 18/20** (`devcontainer-up-image`, `devcontainer-feature-build`) |
| 22 | `devcontainer-subagent` | **fail** (demo dev container `error`, exit status 1) |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (ready 25.0 s after start) |

The same result as on EKS, and for the same reason: Firecracker has no
shared filesystem (no virtio-fs), so Kata copies filesystem volumes into
each container, and the `dev` and `dind` containers see separate copies of
`/home/coder`. Dev container bind-mount sources never exist for the daemon.
The agent's lifecycle ends in `start_error` (its startup script can't bring
up the demo dev container), as on EKS.

## Startup timing (N=5, warm node)

From the shared Kata timing run, raw data in
[`../kata-nested-virt-gke/level4/timing/`](../kata-nested-virt-gke/level4/timing/)
(rows `kata_fc` and `plain`; method in
[`../kata-nested-virt-gke/README.md`](../kata-nested-virt-gke/README.md)).

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kata-fc | 28 / 70.4 | 24 / 27.6 |
| plain | 18 / 58.2 | 14 / 14 |

The kata-fc create p95 comes from one 81 s round (the other four took 26 to
28 s). Every round reached `ready` in the timing runs (no dev container
demo there).
