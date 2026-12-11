# Nitro Sandboxes as Coder workspaces: Level 4

- **Run date:** 2026-12-11
- **Cluster:** a throwaway EKS 1.36 Auto Mode cluster in us-east-2
  ([`deploy/cluster.yaml`](deploy/cluster.yaml), about 13 minutes to
  create), deleted after the run.
- **Coder:** v2.39.6 Community Edition by Helm (chart 2.39.6), with a
  Postgres Deployment ([`deploy/`](deploy/)). **HTTP only**, through an
  internet-facing NLB from EKS Auto Mode's built-in controller
  (`loadBalancerClass: eks.amazonaws.com/nlb`, IP targets). The NLB's
  security group allows port 80 only from the test client's egress IP and
  the cluster's NAT gateway EIP (agents reach the access URL through the NAT
  gateway). `CODER_ACCESS_URL` is the NLB hostname. The chart has no
  `loadBalancerSourceRanges` value, so the ranges are set with the
  `service.beta.kubernetes.io/load-balancer-source-ranges` annotation and
  `spec.loadBalancerSourceRanges` is patched after install.
- **Client:** the Coder v2.39.6 CLI on a host outside the cluster, through
  the CORE-872 Level 4 driver (checks 21 to 24 in the suite's Level 4
  section).
- **Raw output:** [`sandbox/`](sandbox/) (driver output: `level4.jsonl`,
  `summary.txt`, the suite's `results.jsonl` and `security-shape.txt`, and
  every step in `raw/`), [`timing/`](timing/) (startup runs),
  [`ebs-in-sandbox.txt`](ebs-in-sandbox.txt). Addresses and hostnames are
  redacted.

## Template changes

[`template/main.tf`](template/main.tf), against the earlier
[`../template/main.tf`](../template/main.tf):

1. **`/var/lib/docker` is a persistent EBS volume** instead of an
   `emptyDir`: `kubernetes_persistent_volume_claim_v1.docker` (30 GiB gp3,
   `ReadWriteOncePod`, outside `start_count` like the home volume, sandbox
   workspaces only). The Docker socket stays on an `emptyDir`.
2. **`TMPDIR=/home/coder/tmp`** in the agent's `env`, and the startup script
   creates it. `dockerd` runs in the sidecar, so bind-mount sources must be
   on a path both containers mount. The earlier run set this by hand for the
   suite; now every `coder ssh` session gets it.

```diff
@@ resource "coder_agent" "main"
+  env = {
+    TMPDIR = "/home/coder/tmp"
+  }
   startup_script = <<-EOT
     set -e
+    mkdir -p /home/coder/tmp
@@
+resource "kubernetes_persistent_volume_claim_v1" "docker" {
+  count = local.sandbox ? 1 : 0
+  ...
+    access_modes       = ["ReadWriteOncePod"]
+    storage_class_name = var.storage_class
+    resources { requests = { storage = "30Gi" } }
+}
@@ volumes
-          for_each = local.sandbox ? ["dind-sock", "docker-data"] : []
+          for_each = local.sandbox ? [1] : []
           content {
-            name = volume.value
+            name = "dind-sock"
             empty_dir {}
           }
         }
+        dynamic "volume" {
+          for_each = local.sandbox ? [1] : []
+          content {
+            name = "docker-data"
+            persistent_volume_claim {
+              claim_name = kubernetes_persistent_volume_claim_v1.docker[0].metadata[0].name
+            }
+          }
+        }
```

The termination grace period stays at 5 s. Check 24 passed with it.

## EBS inside the sandbox works

The Docker claim is attached to the node and passed into the sandbox VM as a
virtio block device. Inside the guest (`c6a.enclave`), `/var/lib/docker` is
`/dev/vdf`, ext4, 29.4 GiB. Docker uses `overlayfs` (containerd snapshotter)
on it, and the home volume is `/dev/vdd`. See
[`ebs-in-sandbox.txt`](ebs-in-sandbox.txt).

## Result

Workspace `runtime=sandbox`, `devcontainer_demo=true`:

| # | Check | Result | Detail |
|---|---|---|---|
| | `coder ping` | relayed | DERP relay through coderd, not direct (p2p) |
| 21 | `coder-ssh-suite` | pass | **20 of 20** over `coder ssh`, as user `coder` (uid 1000); 79 s including kind |
| 22 | `devcontainer-subagent` | pass | The template's `coder_devcontainer` sub-agent `demo` was connected; `coder ssh <workspace>.demo` worked |
| 23 | `coder-port-forward` | pass | nginx on port 8080 in the sandbox's Docker; `curl` through `coder port-forward --tcp` returned the page |
| 24 | `restart-persistence` | pass | After `coder stop` and `coder start`, the pod and the sandbox VM were new (guest uptime 132 s afterwards), and Docker works. The pulled image and the named volume with its file were still there. CLI start took 5.1 s; the agent was ready 25.6 s after start |

Suite totals compared with the earlier runs of this option:

| Run | Reached with | Score | kind | Feature build |
|---|---|---|---|---|
| Plain sandboxed pod ([`../../nitro-sandbox-eks-auto`](../../nitro-sandbox-eks-auto/findings.md)) | `kubectl exec`, root | 20 of 20 | 155.2 s | 29.4 s |
| Coder workspace, 2026-12-09 ([`..`](../findings.md)) | `kubectl exec`, uid 1000 | 20 of 20 | 38.7 s | 13.6 s |
| Coder workspace, this run | `coder ssh` from outside the cluster | 20 of 20 | 43.1 s | 14.1 s |

The workspace-context record in `results.jsonl` shows `coder: true`, agent
`main`. The template name is empty in it: Coder doesn't set
`CODER_WORKSPACE_TEMPLATE_NAME` in this template's sessions.

## Startup time (create, restart)

N=5 per runtime and mode. Times are from the Coder API, measured from build
creation to agent ready. Create makes a new workspace with new EBS volumes
each time. Restart is stop and start of one workspace, with its volumes
reattached. Sandbox ready includes `dockerd` answering. From
[`timing/pstats.txt`](timing/pstats.txt):

| Runtime | Create p50 / p95 | Restart p50 / p95 | All create | All restart |
|---|---|---|---|---|
| Plain pod, no Docker | 12 / 33 s | 13 / 13.8 s | 37, 12, 10, 10, 17 | 12, 13, 13, 14, 13 |
| Nitro Sandbox with Docker on EBS | **19 / 52.6 s** | **20 / 54.8 s** | 19, 61, 19, 19, 19 | 20, 12, 18, 22, 63 |

- **Typical overhead is about 7 s at p50**, the same as the 2026-12-09
  warm-node run (17 s against 10 s). A second EBS volume (Docker's) didn't
  add measurable time.
- **The p95 values come from Auto Mode moving nodes.** When a workspace
  stops or is deleted, its node can become empty. Auto Mode then
  consolidates it (`DisruptionTerminating ... Empty`), so the next start
  waits for a new node. The 63 s restart matches a new node registering
  during that start. On the new node, the first volume attach failed for
  about 2 s (`CSINode ... does not contain driver ebs.csi.eks.amazonaws.com`)
  before it succeeded. The node count before and after each run stayed at
  3, so the `nodes` field doesn't show these node changes. The 37 s plain
  create is probably the same effect, but its events had expired.
- A restart reuses the Docker volume, so image pulls aren't repeated.

## Not measured

- A direct (p2p) connection: the client and the agents were both behind NAT,
  so `coder ping` was relayed through DERP.
- TLS, and an access URL that isn't limited by source IP.
- Pod Security or admission policy for the `coder-workspaces` namespace.
