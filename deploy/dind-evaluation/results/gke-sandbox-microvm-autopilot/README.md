# GKE Sandbox microvm on GKE Autopilot (Tier D)

- **Run date:** 2026-12-14
- **Cluster:** a throwaway GKE Autopilot cluster, regional us-central1
  (Autopilot is regional only), GKE **1.37.2-gke.1803000** (Regular
  channel), private nodes, Dataplane V2, Cloud NAT with one reserved IP,
  control plane limited to the test client by master authorized networks.
  About 6 minutes to create. Deleted after the run.
- **Nodes:** Autopilot creates them from the ComputeClasses in
  [`cluster/`](cluster/):
  - `microvm`: `machineFamily` n4 then c4, `enableNestedVirtualization: true`,
    `nodePoolConfig.sandbox.type: microvm`. Autopilot created
    **n4-standard-2** and **n4-standard-4** nodes, Container-Optimized OS,
    containerd 2.4.1, node kernel 6.18.60+, Hyperdisk Balanced boot disk.
    The nodes carry the label and taint `sandbox.gke.io/runtime=microvm`
    and the runtime handler `kata-clh`.
  - `n4`: plain N4 nodes for the baseline (Hyperdisk needs N4).
  - Coder and Postgres ran on Autopilot's default nodes (ek-standard-8).
- **Coder:** v2.39.6 by Helm (chart 2.39.6), with a Postgres Deployment.
  **HTTP only**, through a GKE external passthrough load balancer whose
  `loadBalancerSourceRanges` allow only the test client, the cluster's NAT IP,
  and the subnet and pod ranges.
- **Template:** [`template/main.tf`](template/main.tf), the GKE `microvm`
  template, unchanged for this run. It is the Kata Level 4 template with
  `runtimeClassName: microvm`, and on Autopilot the
  `cloud.google.com/compute-class` node selector (`compute_class` variable).
  It also has `plain_node_selector` for plain pods, the cluster autoscaler's
  safe-to-evict annotation instead of Karpenter's, and Hyperdisk Balanced
  storage (variables in
  [`template/vars-auto-microvm.yaml`](template/vars-auto-microvm.yaml)).
  Docker runs in a privileged `dind` sidecar, and a privileged init container
  formats Docker's raw block volume.
- **Raw output:** [`admission/`](admission/). Each attempt directory has the
  pod spec (`pod.yaml`), the server-side dry-run and the real apply response
  (`dryrun.txt`, `apply.txt`, verbatim), and for admitted pods
  `status.txt`, `describe.txt`, `pod.log` and `exec.txt`. The probe script
  is [`admission/attempt.sh`](admission/attempt.sh). The user-namespace
  scripts are in [`admission/scripts/`](admission/scripts/). Addresses, node
  names, the project and the account are redacted.

## Results

1. **The microvm ComputeClass works on Autopilot.** Google's docs disagree on
   this. The concepts page says microVM "Requires GKE Standard nodes with
   nested virtualization enabled". The how-to page gives the ComputeClass
   and says Autopilot ignores its `nodePoolAutoCreation` field. A pod that
   selected the class got nested-virtualization N4 nodes with the microvm
   sandbox.
2. **A fresh cluster has no `microvm` RuntimeClass.** GKE installs it
   (handler `kata-clh`, pod overhead 250m CPU and 384Mi) when the first
   microvm node joins. It then stays after the nodes scale to zero. Until
   then, any pod with `runtimeClassName: microvm` is rejected:
   `pod rejected: RuntimeClass "microvm" not found`
   ([`p0-privileged-before-runtimeclass/`](admission/p0-privileged-before-runtimeclass/)).
   A pod that selects the class without the RuntimeClass brings up a node,
   but it can't tolerate the sandbox taint. So it stays Pending while the
   autoscaler keeps adding nodes
   ([`p1-unprivileged-class-only/`](admission/p1-unprivileged-class-only/)).
3. **A privileged `dockerd` in microvm is rejected at admission** by GKE
   Warden
   ([`p0-privileged/apply.txt`](admission/p0-privileged/apply.txt)):

   ```text
   Error from server (GKE Warden constraints violations): error when creating "…/pod.yaml": admission webhook "warden-validating.common-webhooks.networking.gke.io" denied the request: GKE Warden rejected the request because it violates one or more constraints.
   Violations details: {"[denied by autogke-disallow-privilege]":["container dind is privileged; not allowed in Autopilot"]}
   ```

   The Level 4 template is rejected the same way, on the Deployment itself
   ([`l4-template/create.log`](admission/l4-template/create.log)):
   `{"[denied by autogke-disallow-privilege]":["container dind is privileged; not allowed in Autopilot","init container format-docker-disk is privileged; not allowed in Autopilot"]}`.
4. **Fallbacks** (all with `runtimeClassName: microvm` and the microvm
   class):

   | Attempt | Spec | Admission | Outcome |
   |---|---|---|---|
   | f1 | `capabilities.add: [ALL]` | rejected, `autogke-default-linux-capabilities` | |
   | f2 | SYS_ADMIN, NET_ADMIN, MKNOD, seccomp and AppArmor Unconfined | rejected: "linux capability 'SYS_ADMIN,NET_ADMIN' … not allowed" | |
   | f3 | SYS_ADMIN | rejected | |
   | f4 | NET_ADMIN | rejected | |
   | f5 | MKNOD | admitted | rootful dockerd exits: `mount: permission denied (are you root?)` |
   | f6 | seccomp Unconfined | admitted | same |
   | f7 | AppArmor Unconfined | admitted | same |
   | f8 | `procMount: Unmasked` | invalid: needs `hostUsers: false` | |
   | f9 | `hostUsers: false` | admitted | kubelet: `RuntimeClass handler "kata-clh" does not support user namespaces` |
   | f10 | `hostUsers: false` and `procMount: Unmasked` | rejected, `gke-warden-procmount-limitation`: "Only Default procMount is supported." | |
   | r1 | `docker:dind-rootless` as uid 1000 | admitted | `newuidmap: Could not set caps` |
   | u2 | dockerd as root in a child user namespace (busybox `unshare`) | admitted | dockerd starts, pull works, `docker run` fails (read-only cgroup, no host netns) |
   | u4 | child user namespace with mount, cgroup, net and PID namespaces, slirp4netns | admitted | dockerd starts with its own bridge, pull works, **no container starts** |

   Autopilot allows only these added capabilities: AUDIT_WRITE, CHOWN,
   DAC_OVERRIDE, FOWNER, FSETID, KILL, MKNOD, NET_BIND_SERVICE, NET_RAW,
   SETFCAP, SETGID, SETPCAP, SETUID, SYS_CHROOT, SYS_PTRACE.
   u4 is the furthest any variant got. Inside the child user namespace the
   process has every capability, but the kernel refuses a new procfs mount
   (`permission denied`) while the container's `/proc` has masked
   submounts (`/proc/kcore`, `/proc/keys`, `/proc/sys`, …), and runc needs
   a fresh procfs for every container. Unmasking `/proc` needs
   `procMount: Unmasked` (rejected, f10) or privileged (rejected).
   [`u4-userns-dockerd-full/mount-checks.txt`](admission/u4-userns-dockerd-full/mount-checks.txt)
   and [`docker-checks.txt`](admission/u4-userns-dockerd-full/docker-checks.txt)
   have the output.
   **No admitted `dockerd` can run a container in microvm on Autopilot**, so
   Levels 1 to 3 (Option A), Level 4 and startup timing weren't run.
5. **The guest is a VM.** In every admitted microvm pod,
   `/sys/class/dmi/id/product_name` is `cloud-hypervisor` (sys_vendor
   `Cloud Hypervisor`) and `uname -r` is `6.6.94-g7b99f7ef5fbf`. In a plain
   Coder workspace on the `n4` class, it's `Google Compute Engine` and
   `6.18.60+`, the node's kernel
   ([`l4-template/plain-ssh.txt`](admission/l4-template/plain-ssh.txt)).
   In the guest, `Seccomp: 0` even with the RuntimeDefault profile, which
   matches Google's "seccomp isn't supported" limitation.
6. **Internet egress from microvm pods stalls** through Cloud NAT. TCP
   connects, and small responses arrive, but larger ones time out:
   the Alpine CDN, www.google.com and registry-1.docker.io. This happens with
   or without the metadata NetworkPolicy. Plain pods in the same namespace
   reach the internet. Google endpoints over Private Google Access work
   from microvm (mirror.gcr.io, storage.googleapis.com, us-docker.pkg.dev),
   so the probes pulled Docker Hub images through `mirror.gcr.io`
   ([`egress/`](admission/egress/)). The cause wasn't isolated (Autopilot
   gives no node access).
7. **The metadata NetworkPolicy** (deny egress to 169.254.169.254 and
   169.254.169.252) at first blocked in-cluster traffic from microvm pods
   too: with Dataplane V2, `ipBlock 0.0.0.0/0` doesn't match cluster
   endpoints. The fixed policy, with `namespaceSelector: {}` egress and port
   53, is [`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml).

[`admission/apk-files.txt`](admission/apk-files.txt) lists the Alpine 3.24
packages (util-linux-misc 2.42.3 and its dependencies) that were copied
into u4, because microvm pods couldn't reach the Alpine CDN.
