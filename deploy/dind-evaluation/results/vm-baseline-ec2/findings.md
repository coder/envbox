# Plain VM baseline: Docker on EC2

The reference every Kubernetes option is compared with: Docker installed on
an ordinary VM the way a customer would install it, with no Kubernetes.

- **Run date:** 2026-12-09
- **VM:** EC2 `t3.xlarge` (4 vCPU, 16 GiB), Ubuntu 24.04.5 LTS, kernel
  7.0.0-1021-aws, 40 GB gp3 root disk, IMDSv2 required, in us-east-2. Built
  by the CloudFormation stack [`stack.yaml`](stack.yaml): its own VPC with
  one public subnet, a security group with egress only and no inbound rules,
  and an instance role with only `AmazonSSMManagedInstanceCore`. Deleted
  after the run.
- **Access:** SSM Run Command only. No SSH, no key pair, no open ports.
- **Install:** [`install.sh`](install.sh), run as root. Docker Engine from
  Docker's apt repository (`docker-ce`, `docker-ce-cli`, `containerd.io`,
  `docker-buildx-plugin`, `docker-compose-plugin`), with `ubuntu` added to
  the `docker` group. Then kind and Node.js with the devcontainer CLI. It
  took 56 s.
- **Command:** `./run-suite.sh -k -c -o results/vm-baseline-ec2`, run as
  `ubuntu`.
- **Tools:** Docker 29.10.1, containerd 2.4.2, runc 1.5.3, Compose v5.8.1,
  Buildx v0.39.1, kind v0.33.0, Node.js 22.23.5, `@devcontainers/cli`
  0.87.0.
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt)

## Result

All 20 checks passed, covering use-case levels 1 to 3, with no workarounds.
kind ran with no `/dev/kmsg` workaround, unlike Kata and Nitro Sandboxes.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | detached container, 2.3 s |
| 2. Image builds | 4 of 4 passed | single-stage build, 1.2 s |
| 3. Compose, dev containers and kind | 5 of 5 passed | kind cluster: 55.6 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 2.5 s |
| `devcontainer-feature-build` | 23.1 s (cold: a fresh VM has no build cache) |
| `devcontainer-compose` | 3.2 s |
| `kind-create-cluster` | 55.6 s |

## Startup (single run, not p50/p95)

- **Launch to SSM agent `Online`: 35 s.** That's from the instance's
  `LaunchTime` until SSM reported it online, polled every 2 s after the stack
  finished, so it's an upper bound. It's the closest thing to "agent
  connected" for a VM with no Coder agent.
- Not comparable to the Kubernetes agent-ready numbers: those reuse a warm
  node, while this boots a whole VM. A Coder EC2 workspace adds the Terraform
  build and the agent download on top.

## Security shape

Inside the VM, from [`security-shape.txt`](security-shape.txt):

- `ubuntu` is uid 1000 with no capabilities, but has **passwordless sudo**
  and is in the `docker` group, so it's root on the VM either way. That's the
  normal shape of a VM workspace.
- No seccomp filter on the user's shell, no user namespace (identity map).
  `dockerd` runs as root with its default seccomp profile and cgroup
  namespaces.
- cgroup v2 with the systemd driver. `/dev/fuse`, `/dev/net/tun` and
  `/dev/kmsg` exist; `/dev/kvm` doesn't (a `t3` has no nested
  virtualization).

Boundary:

- **The VM is the boundary.** The user is root inside it, and a container
  escape lands in a VM with nothing else on it. There's no shared kernel with
  other workspaces and no Kubernetes control plane to reach.
- No Pod Security, privileged pods, node runtime installs or operators,
  because there's no cluster.
- The instance profile is reachable from the VM through IMDSv2. A real
  workspace's role must be scoped as tightly as the one here.

## Cost

- `t3.xlarge` on demand in us-east-2: **USD 0.1664 an hour**, about USD 121
  a month running all the time. Plus 40 GB of gp3, about USD 3.20 a month,
  billed while the workspace is stopped too.
- One VM per workspace, sized for the peak: no bin packing as on a shared
  node.

## Workarounds and shortcuts

- None for the suite.
- The VM got its own VPC and public subnet because the sandbox account's
  Control Tower VPC has no internet egress. A customer VM would use their
  normal network.

## Not measured

- A Coder workspace on EC2 (the dogfood `aws-linux` template, which was
  broken at the time). So no agent-ready time, Dev Containers sub-agent, or
  stop and start timing.
- Startup p50 and p95: one launch only.
- Air-gapped installation.
