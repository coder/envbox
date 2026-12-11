# AWS Nitro Sandboxes as Coder workspaces on EKS Auto Mode

- **Run date:** 2026-12-09
- **Cluster:** a throwaway EKS 1.36 Auto Mode cluster in us-east-2 (about 12
  minutes to create), deleted after the run.
- **Coder:** v2.39.6 Community Edition, installed with the Helm chart, with
  a Postgres Deployment ([`deploy/`](deploy/)). The access URL is the
  in-cluster Service (`http://coder.coder.svc.cluster.local`), so there's no
  load balancer or public address. The CLI went through
  `kubectl port-forward`.
- **Template:** [`template/main.tf`](template/main.tf), adapted from
  `examples/integrations/coder` in `aws-samples/sample-eks-nitro-sandbox`
  (commit `9296413`). A `runtime` parameter picks between:
  - `sandbox`: the pod has `runtimeClassName: isolated-sandbox`, a `dev`
    container (`codercom/enterprise-base:ubuntu-20261112`, uid 1000) with the
    Coder agent, and a privileged `docker:29.9.2-dind` sidecar, sharing the
    Docker socket. 2 vCPU and 4 GiB for each container. The sandbox's
    default bandwidth and disk throttles are turned off with
    `sandbox.amazonaws.com/*` annotations, as the AWS blueprint does.
  - `plain`: an ordinary pod with the same `dev` container, 4 vCPU and
    8 GiB, and no Docker. This is the startup baseline.

  Both have a 10 GiB gp3 home volume (`ReadWriteOncePod`). The startup
  script waits for `docker info` in sandbox workspaces, so agent Ready
  includes Docker being ready.
- **Raw output:** [`results.jsonl`](results.jsonl) and
  [`security-shape.txt`](security-shape.txt) (the suite run in the `dev`
  container), [`timing.jsonl`](timing.jsonl) (startup runs, from
  [`timing.sh`](timing.sh))

## Result

All 20 checks passed, run from the workspace's `dev` container as the
workspace user, with Docker in the sidecar:

| Level | Checks | Slowest check |
|---|---|---|
| 1. Docker commands | 11 of 11 passed | under 2 s each |
| 2. Image builds | 4 of 4 passed | under 1 s each |
| 3. Compose, dev containers and kind | 6 of 6 passed | kind: 38.7 s; Feature build: 13.6 s |

kind took 38.7 s, against 155 s in the plain sandboxed pod run
([`nitro-sandbox-eks-auto`](../nitro-sandbox-eks-auto/findings.md)), even
with 2 vCPU for `dockerd` instead of 4. The difference is most likely the
throttle annotations, which that run didn't set. Kata took 33 s.

**The Dev Containers integration works.** A workspace with
`devcontainer_demo=true` installs the devcontainer CLI, and a
`coder_devcontainer` resource starts `/home/coder/demo` (an Alpine dev
container) in the sandbox's Docker. Its sub-agent reached
`connected/ready` next to the main agent.

## Startup time (create to agent Ready)

Five workspaces per runtime, alternating, each deleted before the next. Times
are from the Coder API, measured from build creation. No node was launched
during the runs, so these are **warm-node** numbers.

| Runtime | Build (p50) | Agent connected (p50) | Agent ready, p50 / p95 | Range |
|---|---|---|---|---|
| Plain pod, no Docker | 3 s | 10 s | **10 s / 18 s** | 10 to 19 s |
| Nitro Sandbox with Docker | 3 s | 15 s | **17 s / 18.8 s** | 16 to 19 s |

The sandbox adds about **7 s at p50**: the VM boot, plus `dockerd` starting.
The p95 values are close, because the plain pod's first two runs were slower
(14 and 19 s) than the other three (10 s each). With five samples, p95 is close to the maximum, so treat it as
a rough number.

Not measured here: a **cold node**. The first sandboxed pod on a new cluster
waits for Auto Mode to launch a node. That took 77 s in total in the plain pod
run.

## Security shape

Inside the workspace (`dev` container), from
[`security-shape.txt`](security-shape.txt):

- The workspace user is uid 1000 with **no effective capabilities**. It has
  passwordless `sudo`, which gives root with the container's default
  capability set (`CapEff 00000000a80425fb`), not full privilege.
- No seccomp filter and no user namespace.
- No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun` or `/dev/kmsg`.
- The privileged part is the `dind` sidecar: `dockerd` runs as root with full
  capabilities, inside the same sandbox VM (`c6a.enclave`). The VM is the
  boundary.

Cluster side:

- The same Pod Security result as the plain pod run: `privileged: true` in
  the sidecar means `baseline` and `restricted` reject the pod. The
  `coder-workspaces` namespace had no Pod Security label.
- coderd's built-in provisioner has a Role limited to Deployments and PVCs
  in `coder-workspaces` ([`deploy/workspace-rbac.yaml`](deploy/workspace-rbac.yaml)).
  The chart's own workspace Role is off.
- No node changes, no operators and no special instance types. Auto Mode
  launched `c6a` nodes.

## Workarounds and constraints

- **Bind mounts need a path both containers share.** `dockerd` runs in the
  sidecar, so a bind mount only works for paths the sidecar also mounts. The
  template mounts the home volume into both containers. The suite runs with
  `TMPDIR=$HOME/tmp`, because its default `/tmp` work directory isn't
  visible to the daemon. Any Docker sidecar template has this constraint.
- **kind needs `/dev/kmsg`:** handled by the suite.
- **The devcontainer CLI and kind aren't in the image.** The demo workspace
  installs Node and the CLI at startup, and kind was downloaded before the
  suite ran. A real template would bake them into the image.
- `/var/lib/docker` is an `emptyDir`, so images and containers don't survive
  a workspace restart. The home volume does.

## Not measured yet

- Cold-node startup, and starting a stopped workspace (the home volume
  reattaching).
- More samples (N=5 per runtime here), and different image sizes.
- Persisting `/var/lib/docker` on EBS, and its effect on startup.
- Network policy and egress controls, and air-gapped installation.
- `coder ssh` and the dashboard: the access URL is in-cluster only, so the
  suite ran through `kubectl exec`. A real deployment needs a reachable
  access URL.

## Level 4 run (2026-12-11)

Run against our own Coder v2.39.6 over HTTP, behind an Auto Mode NLB limited
by source IP, with the `coder` CLI on a workstation outside the cluster. The
template now puts the sidecar's `/var/lib/docker` on a persistent EBS claim
instead of `emptyDir`. Details, raw output and the template diff are in
[`level4/`](level4/README.md).

| # | Check | Result |
|---|---|---|
| 21 | `coder-ssh-suite` | pass, 20/20 |
| 22 | `devcontainer-subagent` | pass |
| 23 | `coder-port-forward` | pass |
| 24 | `restart-persistence` | pass (CLI start 5.1 s, agent ready 25.6 s after start) |

- **EBS works inside the sandbox.** The Docker claim reaches the guest as a
  virtio block device (`/dev/vdf`, ext4), and Docker runs `overlayfs` on it.
  After stop and start the pod and sandbox VM are new, and the pulled image
  and the named volume's file are still there.
- `coder ping` was relayed through DERP.
- The suite needs `TMPDIR` on the shared home volume, as with Kata's dind
  sidecar. The run copy of the template sets `TMPDIR=/home/coder/tmp`.

Startup with the persistent template (N=5, agent ready from build creation):

| Runtime | Create p50 / p95 | Restart p50 / p95 |
|---|---|---|
| Nitro Sandbox with Docker | 19 / 52.6 s | 20 / 54.8 s |
| plain pod, no Docker | 12 / 33 s | 13 / 13.8 s |

The overhead is about 7 s at p50, the same as the earlier `emptyDir` run
(17 s against 10 s). The p95 values come from single outliers (61 s and
63 s): Auto Mode removes a node when a stop or delete empties it, so the next
start can wait for a new node.
