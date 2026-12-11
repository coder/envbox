# Kata with Firecracker on nested-virt EKS: Level 4

- **Run date:** 2026-12-11
- **Cluster:** the same throwaway EKS 1.36 cluster as
  [`../../kata-nested-virt-eks/level4/`](../../kata-nested-virt-eks/level4/):
  one dedicated `kata-fc` node (`c8i.2xlarge`, `NestedVirtualization=enabled`)
  with a loop-backed devmapper thin pool and containerd's devmapper
  snapshotter from launch template user data, as in [`../cluster/`](../cluster/).
  kata-deploy 4.4.0, one release with `qemu`, `clh`, `dragonball` and `fc`;
  the `kata-fc` RuntimeClass is pinned to that node with the chart's
  per-shim `runtimeClass.nodeSelector`.
- **Coder:** our own Coder v2.39.6 over **HTTP** behind a source-limited
  Classic Load Balancer; CLI v2.39.6 on a workstation outside the cluster.
- **Workspace:** one, `runtime=kata-fc`, `devcontainer_demo=true`, deleted
  after the run.
- **Driver:** `level4.sh` with the suite run as `TMPDIR=$HOME/tmp`, as for
  the other Kata runtimes.
- **Template diff:** the same Level 4 template as the other Kata runtimes
  (adds the `kata-fc` option; Docker's block volume becomes a persistent
  claim outside `start_count`). See
  [`../../kata-nested-virt-eks/level4/README.md`](../../kata-nested-virt-eks/level4/README.md#template-diff).
- **Raw output:** [`level4.jsonl`](level4.jsonl), [`summary.txt`](summary.txt),
  [`results.jsonl`](results.jsonl), [`security-shape.txt`](security-shape.txt),
  [`raw/`](raw/) (including [`raw/fc-home-probe.txt`](raw/fc-home-probe.txt)).
  Timing in [`timing/`](timing/).

## Result

| # | Check | Result | Detail |
|---|---|---|---|
| | `coder ping` | relayed | DERP over the load balancer |
| 21 | `coder-ssh-suite` | fail | 18 of 20: `devcontainer-up-image` and `devcontainer-feature-build` fail. The rest, including kind, pass. |
| 22 | `devcontainer-subagent` | fail | The `demo` dev container goes to `error` (exit status 1); no sub-agent. The agent reports `start_error`. |
| 23 | `coder-port-forward` | pass | nginx page through `coder port-forward --tcp`. |
| 24 | `restart-persistence` | pass | Docker works after stop and start; image and named volume kept (Docker's data is on the persistent block volume). Agent ready 20 s after start. |

**Why 21 and 22 fail:** Firecracker has no shared filesystem (no
virtio-fs), so Kata copies each filesystem volume into the guest per
container. In the workspace, `/home/coder` is a separate 2 GiB tmpfs in the
`dev` container and in the `dind` sidecar: a file written in `dev` is
absent in `dind` ([`raw/fc-home-probe.txt`](raw/fc-home-probe.txt)). Any
bind mount whose source is in the workspace doesn't exist for the
sidecar's Docker daemon, which breaks dev containers (suite checks and the
Dev Containers integration). For the same reason, writes to `/home/coder`
don't reach the home volume, so home doesn't persist across a restart on
this template. Block volumes (Docker's data) are passed through and do
persist. The in-pod run ([`../option-a/`](../option-a/)) got 20 of 20
because the suite ran in the same container as `dockerd` (a single
`dind` container), with no cross-container bind mounts.

A template with Docker in the same container as the agent (no sidecar)
avoids the cross-container sharing; that isn't tested here.

## Node gotcha: devmapper and `discard_unpacked_layers`

As in the earlier run, an image pulled on the node can't be used by
`kata-fc` until its blobs are fetched again (`failed to extract layer ... to
devmapper ... content digest ... not found`). EKS's containerd sets
`discard_unpacked_layers = true`, and kubelet's pull unpacks for the default
overlayfs snapshotter even for a `kata-fc` pod. This time it happened for
the workspace's own first pull, not only for images that other pods pulled.
Workarounds used:

- taint the node `workload=kata-fc:NoSchedule` and add the toleration to the
  `kata-fc` RuntimeClass `scheduling`, so no other pod lands there;
- `ctr -n k8s.io content fetch` for the workspace and dind images on the
  node after the first pull.

The first workspace waited for this, so its startup isn't comparable; the
timing below ran after the fetch.

## Startup timing (N=5, warm node, images fetched)

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kata-fc | 19 / 20.0 | 11 / 12.0 |
| plain (nested-virt node) | 12 / 15.6 | 4 / 5.6 |

Timing used `devcontainer_demo=false`; every round reached `ready`.
Earlier run: Coder ready p50 15 s (N=5).
