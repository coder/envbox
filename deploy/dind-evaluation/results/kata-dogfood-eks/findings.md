# Kata Containers on dogfood EKS

- **Run date:** 2026-12-08 (first run 2026-12-04 with 17 checks)
- **Workspace:** dogfood `coder-kata` template (Kata VM on the dogfood-cdr EKS
  cluster)
- **Command:** `./run-suite.sh -k -o results/kata-dogfood-eks`
- **Tools:** kind v0.33.0, `@devcontainers/cli` 0.87.0 (Node.js 22.23.4)
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt)

## Result

All 20 checks passed, covering use-case levels 1 to 3, including creating a
kind cluster and three dev container configurations. Memory and CPU limits are enforced in each nested container's
cgroup, and every nested container gets its own network namespace.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | named volume, 1.2 s |
| 2. Image builds | 4 of 4 passed | about 0.5 s each |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 33.1 s |

The dev container checks, added on 2026-12-08:

| Check | Result | Time |
|---|---|---|
| `devcontainer-up-image` | pass | 2.3 s |
| `devcontainer-feature-build` | pass | 3.3 s |
| `devcontainer-compose` | pass | 3.8 s |

The Feature build ran after development runs on the same workspace, so
BuildKit's cache likely shortened it. A first build takes longer.

These durations are for operations inside an already-running workspace. They
are **not** workspace startup time, which still needs measuring (see "Not
measured yet").

## Security shape (inside the workspace)

From [`security-shape.txt`](security-shape.txt):

- The workspace user is uid 1000 and has no effective capabilities, but has
  passwordless `sudo` to root with full capabilities. This is inside the VM
  guest, so the VM stays the boundary.
- `dockerd` runs as root, with full capabilities, inside the Kata VM guest.
  The isolation boundary is the VM, not the container.
- No user namespace is used inside the guest (identity mapping).
- No seccomp filter on the workspace process.
- cgroup v2 is read-only for the workspace user.
- No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun`, or `/dev/kmsg` in the guest.
- Docker Engine 27.5.1, containerd 1.7.23, runc 1.1.14, overlay2 storage.

## Workarounds needed

- **kind needs `/dev/kmsg`.** The guest has no `/dev/kmsg`, so kubelet exits
  with `open /dev/kmsg: no such file or directory`. Mounting `/dev/null` at
  `/dev/kmsg` in the kind node fixes it. The suite applies this
  automatically and records the check as `kind-create-cluster-kmsg-workaround`.

## Node side (not visible from inside, still to confirm)

TODO: confirm with the dogfood infra team.

- Which instance types the Kata node group uses: bare metal or
  nested-virtualization capable.
- How the Kata runtime is installed on the nodes (for example kata-deploy
  DaemonSet, custom AMI) and the `RuntimeClass` it registers.
- Whether the workspace pod itself is privileged or needs Pod Security
  exceptions.
- Kata and guest kernel versions.

## Related dogfood history

[DOG-65](https://linear.app/codercom/issue/DOG-65/scale-dogfood-horizontally-by-moving-templates-to-kubernetes)
moved dogfood development to `coder-kata`. It records:

- a cgroup and Postgres failure that has since been fixed, with Docker memory
  limits kept;
- prebuilds that work across clusters;
- an open question on whether network policies work inside Kata, for
  `coder-workflow-bot`.

## Not measured yet

- Workspace startup time (create to agent Ready) as p50 and p95, compared
  with a plain pod workspace on the same cluster.
- GKE.
- Air-gapped installation.
- Nested virtualization inside the guest. There is no `/dev/kvm`, even though
  the CPU advertises `vmx`, so KubeVirt and Firecracker can't run nested
  inside a Kata workspace as configured.

## Level 4 smoke test (2026-12-11)

One throwaway `coder-kata` workspace on dogfood, used to test the Level 4
driver. Dogfood isn't the Level 4 test setup, so this describes the
`coder-kata` template. Details are in [`level4/`](level4/README.md).

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | fail: the pulled image is gone after stop and start; Docker and the named volume's file survive |
