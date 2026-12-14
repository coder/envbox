# Docker-in-Kubernetes evaluation

This directory holds a shared test suite and per-candidate results for
comparing ways to run Docker inside Kubernetes workspaces: Envbox, direct
Sysbox, native user namespaces, rootless Podman, Kata Containers, KubeVirt,
and others.

Every candidate runs the same suite, so results can be compared side by side.
This work re-tests the August 2026 spikes in
[`plat-370-experiments`](https://github.com/coder/envbox/tree/george/plat-370-eks-dind-experiment/deploy/plat-370-experiments)
on current versions and adds candidates that were not tested then.

## Running the suite

Run the suite from inside a workspace that uses the candidate runtime:

```sh
./run-suite.sh -o results/<candidate>-<cluster>
```

| Flag | Meaning |
|---|---|
| `-o DIR` | Where to write results. Defaults to `./results/<hostname>-<timestamp>`. |
| `-l N` | Highest use-case level to run, from 1 to 3. Defaults to 3. |
| `-k` | Also create a kind cluster in level 3. This is slow and pulls a large image. |
| `-c` | Keep running later levels after a level fails, to see everything that works. |

| Variable | Meaning |
|---|---|
| `ENGINE` | Container CLI to test. Defaults to `docker`. `podman` also works. |
| `ALPINE_IMAGE`, `NGINX_IMAGE` | Test images. Point them at a mirror for air-gapped clusters. |
| `DEVCONTAINER_FEATURE` | Feature for the dev container build check. Defaults to `ghcr.io/devcontainers/features/common-utils:2`. |

The script needs `bash`, `curl`, and `python3`. It exits non-zero if any check
fails. The dev container checks also need the
[`@devcontainers/cli`](https://github.com/devcontainers/cli) `devcontainer`
command on `PATH`. Without it, the suite skips them. With `ENGINE=podman`,
the suite passes `--docker-path podman` to the CLI.

## What it checks

Use cases run in order. A level runs only if every earlier level passed,
unless `-c` is set.

| Level | Use case | Checks |
|---|---|---|
| 1 | Docker commands | Engine reachable, pull, run, outbound network, detached container, exec, published port, named volume persistence, memory and CPU limits enforced in the container's cgroup, nested container has its own network namespace |
| 2 | Image builds | Single-stage build, multi-stage build, run the built image, Buildx available |
| 3 | Compose and nested tools | Compose with service-name networking; dev containers from an image, with a Feature (forces an image build), and from Compose with two services; kind cluster (with `-k`) |

## Output

Each run writes two files:

- `results.jsonl`: one line per check with the level, check name, `pass` or
  `fail`, duration in seconds, and the last lines of output for failures.
- `security-shape.txt`: what the workspace looks like from inside:
  - user ID and capabilities;
  - seccomp status;
  - user namespace mapping;
  - cgroup mode;
  - which devices exist (`/dev/kvm`, `/dev/fuse`, `/dev/net/tun`,
    `/dev/kmsg`);
  - engine version and security options.

`results.jsonl` also starts with one record that isn't a check, so it isn't
counted in the totals: `{"record": "workspace-context", ...}` with the Coder
agent's `CODER`, `CODER_WORKSPACE_TEMPLATE_NAME` and
`CODER_WORKSPACE_AGENT_NAME` (empty outside a Coder workspace). Anything that
scores results counts only rows with a `check` field. Results from before
this record keep their totals.

The suite can't see the node side of the security shape: privileged pods,
node runtime installs, cluster operators, and instance-type requirements. Each
candidate's `findings.md` must record those by hand.

## Level 4: Coder workspace

Levels 1 to 3 run inside the workspace, where a session that came in through
`kubectl exec` looks the same as one through `coder ssh`. Level 4 is run by a
driver from **outside the cluster** with the `coder` CLI, against a real
Coder workspace. It applies only to the VM and microVM options (Kata,
Nitro Sandboxes, KubeVirt, GKE Sandbox).

| # | Check | Passes when |
|---|---|---|
| 21 | `coder-ssh-suite` | `coder ssh` connects, and this suite, copied in and run in that session as the workspace user (`-k -c`), gets the same totals as the option's in-pod run. `coder ping` records whether the connection is direct or relayed. |
| 22 | `devcontainer-subagent` | A dev container started through the Dev Containers integration shows a connected sub-agent, and `coder ssh <workspace>.<sub-agent>` works. A template without a dev container fails this check. |
| 23 | `coder-port-forward` | `docker run -d -p 8080:80` nginx in the workspace, then `coder port-forward --tcp` and `curl` from outside return the nginx page. |
| 24 | `restart-persistence` | After pulling an image and writing a file to a named volume, `coder stop` and `coder start`: Docker works, and the image and the file are still there. Docker's data must be on a persistent volume. |

Each Level 4 run is stored under `results/<candidate>/level4/`, with a
`README.md` (Coder version, how Coder was reached, template changes),
`level4.jsonl` (one line per check), and the suite's own `results.jsonl` and
`security-shape.txt` from check 21.

## Results

| Candidate | Cluster | Levels passed | Level 4 (2026-12-11) | Findings |
|---|---|---|---|---|
| Kata Containers | dogfood EKS (`coder-kata`) | 1 to 3, 20 of 20 (kind needs a `/dev/kmsg` workaround) | 21 to 23 pass; 24 fails (the pulled image is gone after restart). [Smoke test](results/kata-dogfood-eks/level4/README.md) | [findings](results/kata-dogfood-eks/findings.md) |
| Kata Containers: QEMU, Cloud Hypervisor, Dragonball | EKS 1.36 managed node group, `c8i.2xlarge` with nested virtualization (throwaway cluster) | 1 to 3, 20 of 20 for each VMM, in a pod and as a Coder workspace (Dev Containers sub-agent works). Needs `/var/lib/docker` on a block volume and the Docker socket on a guest tmpfs. Agent ready p50 19 to 20 s against 14 s for a plain pod. | 21 to 24 pass for each VMM. [Level 4](results/kata-nested-virt-eks/level4/README.md) | [findings](results/kata-nested-virt-eks/findings.md) |
| Kata Containers: Firecracker | EKS 1.36 managed node group, `c8i.2xlarge` with nested virtualization and a devmapper thin pool (throwaway cluster) | 1 to 3, 20 of 20 (kind needs the `/dev/kmsg` workaround), in a pod and as a Coder workspace. Images already unpacked for overlayfs don't start until their layers are re-fetched (EKS discards them). Agent ready p50 15 s against 14 s for a plain pod (warm node, N=5). | 23 and 24 pass; 21 (18 of 20) and 22 fail by design: no shared filesystem, so the dind sidecar can't see home. [Level 4](results/kata-firecracker-eks/level4/README.md) | [findings](results/kata-firecracker-eks/findings.md) |
| KubeVirt | EKS 1.36 managed node group, `c8i.2xlarge` with nested virtualization, KubeVirt v1.10.0 and CDI v1.67.0 (throwaway cluster, Coder v2.39.6) | 1 to 3, 20 of 20 in the VM with no workarounds; the agent connects. Hardware KVM (`domain type='kvm'`). `virt-launcher` passes Pod Security `baseline`; `virt-handler` is privileged. Agent ready p50 131 s on a cold create (CDI image import plus cloud-init) and 29 s on restart, against 14 s for a plain pod. The 1.10 operator needs a patch to run without a control-plane node. | 21 to 24 pass (golden image; create p50 149 s). [Level 4](results/kubevirt-eks-nested-virt/level4/README.md) | [findings](results/kubevirt-eks-nested-virt/findings.md) |
| AWS Nitro Sandboxes | EKS 1.36 Auto Mode (throwaway cluster, suite in a plain pod) | 1 to 3, 20 of 20 (kind needs a `/dev/kmsg` workaround). Privileged `dockerd` inside the sandbox VM; Pod Security `baseline` and `restricted` reject the pod. | See the Coder workspace row | [findings](results/nitro-sandbox-eks-auto/findings.md) |
| AWS Nitro Sandboxes, as Coder workspaces | EKS 1.36 Auto Mode (throwaway cluster, Coder v2.39.6, dind sidecar) | 1 to 3, 20 of 20, plus a Dev Containers sub-agent. Agent ready p50 17 s against 10 s for a plain pod (warm node, N=5). | 21 to 24 pass, Docker data on EBS inside the sandbox. [Level 4](results/nitro-sandbox-coder-workspace/level4/README.md) | [findings](results/nitro-sandbox-coder-workspace/findings.md) |
| Plain VM (baseline, no Kubernetes) | EC2 `t3.xlarge`, Ubuntu 24.04, Docker 29.10.1 from Docker's apt repo (throwaway VM) | 1 to 3, 20 of 20 with no workarounds; kind needs no `/dev/kmsg` fix. User is root through sudo and the `docker` group; the VM is the boundary. 35 s from launch to SSM agent online. | Not in scope | [findings](results/vm-baseline-ec2/findings.md) |
| Envbox 0.6.9 | EKS 1.36 Auto Mode, Bottlerocket, `m6i.2xlarge` NodePool with August's sysctl node prep (throwaway cluster, in a pod and as Coder v2.39.6 workspaces) | 1 to 3 except kind, 19 of 20. kind fails because Sysbox 0.7.1 refuses the new mount API that current util-linux uses; an old `kindest/node:v1.31.0` works. Privileged outer pod; Pod Security `baseline` and `restricted` reject it. Agent ready p50 41 s on create and 23 s on restart, against 10 s and 5 s for a plain pod (warm node, N=5). | Not in scope | [findings](results/envbox-eks-auto-bottlerocket/findings.md) |
| Native user namespaces (`hostUsers: false`, rootful `dockerd`) | EKS 1.36 AL2023 managed node group, `m6i.2xlarge`, containerd `cgroup_writable` RuntimeClass (throwaway cluster, suite in a pod) | 1 to 3 except kind, 19 of 20. Not privileged, but needs `SYS_ADMIN`, `NET_ADMIN`, no seccomp and unmasked `/proc`; Pod Security `baseline` and `restricted` reject it. `/sys` is read-only, so `--privileged` nested containers and kind fail. | Not in scope | [findings](results/userns-eks-mng-al2023/findings.md) |
| Rootless Podman | dogfood EKS (`podman-rootless`) | 2 only. 13 of 20 with the Docker CLI, 13 of 19 with the Podman CLI: no limits, no network isolation, no Compose (plain or dev container) or kind. Dev container Features build only with the Podman CLI. | Not in scope | [findings](results/podman-rootless-dogfood-eks/findings.md) |
| Air gap: Kata QEMU and KubeVirt | EKS 1.36 fully private cluster (no internet gateway or NAT), every image from private ECR (throwaway cluster) | 19 of 20 for both with preparation (only `outbound-network` fails, by design); 17 of 20 with the image mirror alone (dev container Features need a package mirror, kind needs a mirrored node image). | Not in scope | [results](results/airgap-eks/README.md) |
| Kata Containers: QEMU, Cloud Hypervisor, Dragonball | GKE 1.37 Standard, `n4-standard-8` Ubuntu node pool with nested virtualization (throwaway cluster, Coder v2.39.6) | 1 to 3, 20 of 20 for each VMM, in a pod (kind needs the `/dev/kmsg` workaround). The EKS storage layout works unchanged: `/var/lib/docker` on a raw Block Hyperdisk. Agent ready p50 28 to 30 s on create and 26 to 28 s on restart, against 18 s and 14 s for a plain pod (warm nodes, N=5). | Level 4 (2026-12-14): 21 to 24 pass for each VMM. [Level 4](results/kata-nested-virt-gke/README.md) | [findings](results/kata-nested-virt-gke/findings.md) |
| Kata Containers: Firecracker | GKE 1.37 Standard, dedicated `n4-standard-8` Ubuntu pool with nested virtualization and a devmapper thin pool set up by a privileged DaemonSet (throwaway cluster) | 1 to 3, 20 of 20 (kind needs the `/dev/kmsg` workaround), in a pod. Images already unpacked for overlayfs need their layers re-fetched, as on EKS. Agent ready p50 28 s on create and 24 s on restart, against 18 s and 14 s for a plain pod (warm node, N=5). | Level 4 (2026-12-14): 23 and 24 pass; 21 (18 of 20) and 22 fail by design, as on EKS: no shared filesystem, so the dind sidecar can't see home. [Level 4](results/kata-firecracker-gke/README.md) | [findings](results/kata-firecracker-gke/findings.md) |
| KubeVirt | GKE 1.37 Standard, `n4-standard-8` Ubuntu pool with nested virtualization, KubeVirt v1.10.0 and CDI v1.67.0 (throwaway cluster, Coder v2.39.6) | 1 to 3, 20 of 20 in a golden-image VM with no workarounds (2 vCPU and 4 GiB, against 4 and 8 on EKS). The EKS `virt-operator` patch is needed on GKE too. CDI clones Hyperdisk with a CSI clone: agent ready p50 76 s on create and 50 s on restart, against 18 s and 14 s for a plain pod (warm nodes, N=5). | Level 4 (2026-12-14): 21 to 24 pass (golden image). [Level 4](results/kubevirt-gke-nested-virt/README.md) | [findings](results/kubevirt-gke-nested-virt/findings.md) |
| GKE Sandbox `microvm` | GKE 1.37 Standard, `n4-standard-8` COS pool with `--sandbox type=microvm` and nested virtualization (throwaway cluster, Coder v2.39.6, dind sidecar) | 1 to 3, 20 of 20 (kind needs the `/dev/kmsg` workaround). Privileged `dockerd` and a raw Block Hyperdisk work inside the VM. Downloads stall until hardware GRO is turned off on the node (`rx-gro-hw off`, not persistent), and every result used that workaround. Agent ready p50 26 s on create and 16 s on restart, against 18 s and 14 s for a plain pod (warm node, N=5). | Level 4 (2026-12-14): 21 to 24 pass, with Docker's disk formatted by the dind container (an init container leaves the disk image locked). [Level 4](results/gke-sandbox-microvm-standard/README.md) | [findings](results/gke-sandbox-microvm-standard/findings.md) |
| GKE Sandbox `microvm` on Autopilot (Tier D) | GKE 1.37 Autopilot with a `microvm` ComputeClass (throwaway cluster, Coder v2.39.6) | None. GKE Warden rejects privileged pods and `SYS_ADMIN`. Admitted variants can't start a container: runc needs a fresh procfs, and that needs `procMount: Unmasked` or privileged, which Warden also rejects. | Level 4 (2026-12-14): not run; Warden rejects the template's Deployment. | [findings](results/gke-sandbox-microvm-autopilot/findings.md) |
