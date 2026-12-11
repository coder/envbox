# Kata on nested-virt EKS: Level 4 (QEMU, Cloud Hypervisor, Dragonball)

- **Run date:** 2026-12-11
- **Cluster:** throwaway EKS 1.36, managed node groups on AL2023:
  `nested-virt` 3 x `c8i.2xlarge` (`NestedVirtualization=enabled`) and a
  dedicated `kata-fc` node (see [`../../kata-firecracker-eks/level4/`](../../kata-firecracker-eks/level4/)).
  kata-deploy 4.4.0 with the `qemu`, `clh`, `dragonball` and `fc` shims in
  one release.
- **Coder:** our own Coder v2.39.6 (Helm chart 2.39.6) over **HTTP**, behind
  a Classic Load Balancer from the in-tree AWS cloud provider, limited by
  source IP to the test workstation and the cluster's NAT gateway (agents
  reach coderd through the public URL). The CLI (v2.39.6) ran on a
  workstation outside the cluster. The coder chart 2.39.6 has no
  `loadBalancerSourceRanges` value, so the ranges are set with the
  `service.beta.kubernetes.io/load-balancer-source-ranges` annotation.
- **Workspaces:** one per runtime, created with `devcontainer_demo=true`
  and parameter defaults, deleted after the run.
- **Driver:** `level4.sh` (checks 21 to 24 from outside, `coder` CLI only),
  with the suite run as `TMPDIR=$HOME/tmp ./run-suite.sh -k -c` so dev
  container bind mounts use a path the dind sidecar shares (as in
  [`../option-b/`](../option-b/)). A first attempt without `TMPDIR` got 18 of
  20 (`devcontainer-up-image`, `devcontainer-feature-build`: the bind-mount
  source in the workspace's `/tmp` doesn't exist for the sidecar's daemon);
  it isn't kept here.
- **Raw output:** `<runtime>/level4.jsonl` (one line per check),
  `summary.txt`, the suite's `results.jsonl` and `security-shape.txt` from
  check 21, and every step in `raw/`. Addresses and hostnames are redacted.
  Timing in [`timing/`](timing/).

## Template diff

From [`../option-b/template/main.tf`](../option-b/template/main.tf) (same
template as the earlier Option B run):

- adds the `kata-fc` runtime option;
- Docker's data block volume moves from an `ephemeral` claim (created and
  deleted with the pod) to `kubernetes_persistent_volume_claim_v1.docker`
  (Block, RWO, 30 GiB, `count = sandbox ? 1 : 0`), outside `start_count`
  like `home`, so images, volumes and build cache survive stop and start.
  It's deleted with the workspace.

## Result

| # | Check | QEMU | Cloud Hypervisor | Dragonball |
|---|---|---|---|---|
| | `coder ping` | relayed (DERP) | relayed | relayed |
| 21 | `coder-ssh-suite` | pass, 20/20 | pass, 20/20 | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass | pass | pass |
| 23 | `coder-port-forward` | pass | pass | pass |
| 24 | `restart-persistence` | pass (ready 23 s after start) | pass (17 s) | pass (27 s) |

- 21: the full suite as user `coder` over `coder ssh` from outside the
  cluster; totals match the earlier in-pod and Option B runs (20 of 20).
- 22: the template's `demo` dev container started through the Dev
  Containers integration; its sub-agent connected and
  `coder ssh <workspace>.demo` worked.
- 23: nginx `-p 8080:80` in the workspace, `coder port-forward --tcp`,
  `curl` from the workstation returned the nginx page.
- 24: after `coder stop` and `coder start`, Docker works and the pulled
  image and the named volume's file are still there.
- `coder ping` was relayed through DERP over the load balancer every time:
  there is no direct (p2p) UDP path from the workstation to the pods.
- The workspace-context record in `results.jsonl` has `coder: true` and
  agent `main`; the template name is empty (`CODER_WORKSPACE_TEMPLATE_NAME`
  isn't set in a `coder ssh` session on v2.39.6).

## Startup timing (N=5, warm nodes)

`ready_s` = build created to agent ready, from the Coder API. Create: new
workspace each round (new home and Docker volumes), deleted after. Restart:
`coder stop` then `coder start` on one workspace. `plain` is the same
template without Kata or Docker, on the same cluster.

| Runtime | Create p50 / p95 (s) | Restart p50 / p95 (s) |
|---|---|---|
| kata-qemu | 17 / 17.8 | 19 / 26.4 |
| kata-clh | 17 / 18.8 | 12 / 12.0 |
| kata-dragonball | 18 / 19.8 | 13 / 15.4 |
| plain | 12 / 15.6 | 4 / 5.6 |

Earlier Option B (ephemeral Docker volume): Kata 19 to 20 s, plain 14 s.
