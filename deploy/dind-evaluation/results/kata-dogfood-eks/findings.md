# Kata Containers on dogfood EKS

- **Run date:** 2026-12-04
- **Workspace:** dogfood `coder-kata` template (Kata VM on the dogfood-cdr EKS
  cluster)
- **Command:** `./run-suite.sh -k -o results/kata-dogfood-eks`
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt)

## Result

All 17 checks passed, covering use-case levels 1 to 3, including creating a
kind cluster. Memory and CPU limits are enforced in each nested container's
cgroup, and every nested container gets its own network namespace.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | named volume, 1.2 s |
| 2. Image builds | 4 of 4 passed | about 0.5 s each |
| 3. Compose and kind | 2 of 2 passed | kind cluster: 31.3 s |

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
