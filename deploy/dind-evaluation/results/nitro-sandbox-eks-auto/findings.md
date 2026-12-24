# AWS Nitro Sandboxes on EKS Auto Mode

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 Auto Mode cluster in us-east-2, created
  with `eksctl create cluster --enable-auto-mode` (about 12 minutes) and
  deleted after the run. No Coder deployment: the suite ran in a plain pod
  (Option A in the CORE-872 notes), not in a Coder workspace.
- **Pod:** [`suite-pod.yaml`](suite-pod.yaml). It's
  `runtimeClassName: isolated-sandbox`, running the `docker:29.9.2-dind`
  image with `privileged: true`, sized at 4 vCPU and 8 GiB. It's based on
  `examples/ci-cd/docker-builds/deploy/hello-docker.yaml` in
  `aws-samples/sample-eks-nitro-sandbox` (commit `9296413`).
- **Command:** `./run-suite.sh -k -c -o results/nitro-sandbox-eks-auto`,
  run with `kubectl exec` as root inside the pod.
- **Tools:** Docker 29.9.2, Compose v5.6.1, Buildx v0.38.1, kind v0.33.0,
  `@devcontainers/cli` 0.87.0. The CLI tools were installed in the pod with
  `apk` and `npm`, which is why the sample's read-only root filesystem is
  turned off.
- **Raw output:** [`results.jsonl`](results.jsonl),
  [`security-shape.txt`](security-shape.txt)

## Result

All 20 checks passed, covering use-case levels 1 to 3. Memory and CPU limits
are enforced in each nested container's cgroup, and each nested container
gets its own network namespace.

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | first `docker run`, 6.5 s (cold image unpack) |
| 2. Image builds | 4 of 4 passed | about 0.5 s each |
| 3. Compose, dev containers and kind | 6 of 6 passed | kind cluster: 155.2 s |

| Check | Time |
|---|---|
| `devcontainer-up-image` | 1.3 s |
| `devcontainer-feature-build` | 29.4 s (cold: a fresh sandbox has no build cache) |
| `devcontainer-compose` | 1.6 s |
| `kind-create-cluster-kmsg-workaround` | 155.2 s |

kind passed with the same `/dev/kmsg` workaround as Kata. It took about 5
times as long as on Kata (33 s), probably because the sandbox starts with no
image cache and gets 4 vCPU.

## Startup (single run, not p50/p95)

- **First sandboxed pod: 77 s to Ready.** That includes Auto Mode launching
  a node for the first sandbox (`c6a.2xlarge`, Bottlerocket 2026.11.18,
  kernel 6.18.62).
- **Second pod on the warm node: 16.9 s** to Ready, at 1 vCPU and 2 GiB.
  "Ready" means `dockerd` answers `docker info`. The readiness probe polls
  every 5 seconds, so the real time is a few seconds less. AWS's sample
  reports about 5 to 6 seconds for a sandbox without Docker.

## Isolation evidence

From inside the pod:

- `/sys/class/dmi/id/product_name` is `c6a.enclave`, while the node is a
  `c6a.2xlarge`.
- The block devices are virtio (`vda`, `vdb`, `vdc`), not the instance's NVMe.
- Guest uptime was 18.7 s right after start: the VM booted with the pod.
- 4 vCPUs and about 8 GiB of memory, matching the pod's requests.

## Security shape

Inside the sandbox, from [`security-shape.txt`](security-shape.txt):

- The pod runs as **root with full capabilities, no seccomp filter and no
  user namespace**, and `dockerd` is privileged. AWS's design scopes that
  privilege to the pod's own guest kernel: the VM is the boundary.
- cgroup v2 is writable, which is why limits and kind work.
- No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or `/dev/kmsg`.

Cluster side:

- **Pod Security admission rejects the pod at `restricted` and `baseline`**
  because of `privileged: true`, even though the privilege stays inside the
  VM. It's admitted only in a `privileged` namespace. Server-side dry runs:
  - `restricted`: rejected (`privileged`, `allowPrivilegeEscalation`, and
    the other restricted rules)
  - `baseline`: rejected (`privileged`)
  - `privileged`: admitted

  So a customer must allow a privileged namespace for the workspaces, or use
  a policy engine rule that permits `privileged` only together with
  `runtimeClassName: isolated-sandbox`. That's a policy conversation, not
  a node change.
- No node changes, no installers, no operators, and no KVM instance types.
  The runtime classes come with every Auto Mode cluster. AWS documents no
  extra charge for Nitro Sandboxes.
- AWS only, and EKS Auto Mode or nodes on a sandbox-enabled AMI.

## Workarounds and shortcuts

- **kind needs `/dev/kmsg`:** handled by the suite, the same as on Kata.
- **Writable root filesystem:** turned off `readOnlyRootFilesystem` to
  install the suite's tools. A real template would bake them into the image.

## Not measured yet

- A real Coder workspace (agent, Dev Containers sub-agent, startup p50 and
  p95 from create to agent Ready). That's Option B; the sample repo has an
  `examples/integrations/coder` blueprint to start from.
- Persistent storage: the run used `emptyDir`. Workspaces need an EBS volume
  for the home directory and `/var/lib/docker`, and the sandbox is fixed in
  size at boot.
- Network policy and egress controls.
- Air-gapped installation, and GKE (there's no equivalent there).
