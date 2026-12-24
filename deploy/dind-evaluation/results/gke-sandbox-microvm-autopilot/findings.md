# GKE Sandbox `microvm` on GKE Autopilot (Tier D)

The Tier D question for GKE: can Autopilot run Docker in a per-pod VM, the
way [AWS Nitro Sandboxes](../nitro-sandbox-eks-auto/findings.md) does on EKS
Auto Mode? GKE Sandbox `microvm` is Google-managed Kata with Cloud
Hypervisor. On Standard, a privileged `dockerd` runs inside it and passes
Levels 1 to 4 ([`gke-sandbox-microvm-standard`](../gke-sandbox-microvm-standard/findings.md)).

**The answer is no.** Autopilot runs `microvm` pods, but its admission
controller, GKE Warden, rejects every pod spec that would let `dockerd`
start a container.

- **Run date:** 2026-12-14
- **Cluster:** a throwaway GKE Autopilot cluster, regional us-central1
  (Autopilot is regional only), GKE 1.37.2-gke.1803000, Regular channel,
  private nodes, Dataplane V2, Cloud NAT. About 6 minutes to create.
  Deleted after the run.
- **Nodes:** Autopilot creates them from the ComputeClasses in
  [`cluster/`](cluster/):
  - `microvm` ([`cluster/microvm-computeclass.yaml`](cluster/microvm-computeclass.yaml)):
    `machineFamily` n4 then c4, `enableNestedVirtualization: true`,
    `nodePoolConfig.sandbox.type: microvm`. Autopilot created
    `n4-standard-2` and `n4-standard-4` nodes on COS (kernel 6.18.60+,
    containerd 2.4.1), labeled and tainted `sandbox.gke.io/runtime=microvm`,
    with the runtime handler `kata-clh`.
  - `n4`: plain N4 nodes for the baseline.
  - Coder and Postgres ran on Autopilot's default nodes.
- **Coder:** v2.39.6 by Helm over HTTP, behind a GKE load balancer limited
  by source range.
- **Template:** [`template/main.tf`](template/main.tf), the Standard
  `microvm` template with the `cloud.google.com/compute-class` node selector
  set ([`template/vars-auto-microvm.yaml`](template/vars-auto-microvm.yaml)).
  Docker runs in a privileged `dind` sidecar, and a privileged init
  container formats Docker's block volume.
- **Probes:** [`admission/attempt.sh`](admission/attempt.sh) renders a
  `docker:dind` pod for each security context variant. Each directory in
  [`admission/`](admission/) has the pod spec (`pod.yaml`), the server-side
  dry-run and the real apply response (`dryrun.txt`, `apply.txt`,
  verbatim). For admitted pods, it also has `status.txt`, `describe.txt`,
  `pod.log` and `exec.txt`. Addresses, node names, the project and the
  account are redacted.

## Result

| Level | Result |
|---|---|
| 1 to 3 (Option A) | not run: no admitted `dockerd` can start a container |
| 4 (Coder workspace) | not run: Warden rejects the template's Deployment |
| Startup timing | not run |

A `microvm` pod with no Docker does run. A plain Coder workspace on the
`n4` class also worked as a sanity check: agent ready 183 s after
`coder create`, a single run on a cold node.

## Admission responses

All attempts set `runtimeClassName: microvm` and the `microvm` compute
class, except where noted. The quotes are verbatim from `apply.txt`, except
that the local path of `pod.yaml` is shortened to `…/pod.yaml`.

**Privileged** ([`p0-privileged/apply.txt`](admission/p0-privileged/apply.txt)):

```text
Error from server (GKE Warden constraints violations): error when creating "…/pod.yaml": admission webhook "warden-validating.common-webhooks.networking.gke.io" denied the request: GKE Warden rejected the request because it violates one or more constraints.
Violations details: {"[denied by autogke-disallow-privilege]":["container dind is privileged; not allowed in Autopilot"]}
```

The same privileged pod without `runtimeClassName` got the same response
([`p2-privileged-noruntime/apply.txt`](admission/p2-privileged-noruntime/apply.txt)).
The Level 4 template is rejected the same way, on the Deployment itself
([`l4-template/create.log`](admission/l4-template/create.log)):

```text
Violations details: {"[denied by autogke-disallow-privilege]":["container dind is privileged; not allowed in Autopilot","init container format-docker-disk is privileged; not allowed in Autopilot"]}
```

**Added capabilities** ([`f3-sysadmin/apply.txt`](admission/f3-sysadmin/apply.txt);
f1, f2 and f4 differ only in the capability named):

```text
Violations details: {"[denied by autogke-default-linux-capabilities]":["linux capability 'SYS_ADMIN' on container 'dind' not allowed; Autopilot only allows the capabilities: 'AUDIT_WRITE,CHOWN,DAC_OVERRIDE,FOWNER,FSETID,KILL,MKNOD,NET_BIND_SERVICE,NET_RAW,SETFCAP,SETGID,SETPCAP,SETUID,SYS_CHROOT,SYS_PTRACE'."]}
```

**Unmasked `/proc`** ([`f8-allowescalation-procmount/apply.txt`](admission/f8-allowescalation-procmount/apply.txt)
and [`f10-hostusers-false-procmount-unmasked/apply.txt`](admission/f10-hostusers-false-procmount-unmasked/apply.txt)):

```text
The Pod "adm-f8-allowescalation-procmount" is invalid: spec.containers[0].securityContext.procMount: Invalid value: "Unmasked": `hostUsers` must be false to use `Unmasked`
```

```text
Violations details: {"[denied by gke-warden-procmount-limitation]":["GKE Warden blocked container dind from using Unmasked procMountType. Only Default procMount is supported."]}
```

**User namespaces** were admitted, but the pod never started
([`f9-hostusers-false/describe.txt`](admission/f9-hostusers-false/describe.txt)):

```text
Failed to create pod sandbox: can't set `spec.hostUsers: false`, RuntimeClass handler "kata-clh" does not support user namespaces
```

## Fallbacks

| Attempt | Spec | Admission | Outcome |
|---|---|---|---|
| p0 | `privileged: true` | rejected, `autogke-disallow-privilege` | |
| f1 | `capabilities.add: [ALL]` | rejected, `autogke-default-linux-capabilities` | |
| f2 | SYS_ADMIN, NET_ADMIN, MKNOD, seccomp and AppArmor Unconfined | rejected, `autogke-default-linux-capabilities` | |
| f3 | SYS_ADMIN | rejected, `autogke-default-linux-capabilities` | |
| f4 | NET_ADMIN | rejected, `autogke-default-linux-capabilities` | |
| f5 | MKNOD | admitted | rootful `dockerd` exits: `mount: permission denied (are you root?)` |
| f6 | seccomp Unconfined | admitted | the same |
| f7 | AppArmor Unconfined | admitted | the same |
| f8 | `procMount: Unmasked` | invalid: needs `hostUsers: false` | |
| f9 | `hostUsers: false` | admitted | kubelet: `kata-clh` doesn't support user namespaces |
| f10 | `hostUsers: false` and `procMount: Unmasked` | rejected, `gke-warden-procmount-limitation` | |
| r1 | `docker:dind-rootless` as uid 1000 | admitted | `newuidmap: Could not set caps` |
| u2 | `dockerd` as root in a child user namespace (busybox `unshare`) | admitted | `dockerd` starts and pulls; `docker run` fails on a read-only cgroup and the host netns |
| u4 | child user namespace with mount, cgroup, net and PID namespaces, and slirp4netns | admitted | `dockerd` starts with its own bridge and pulls; no container starts |

## The hard stop

u4 got furthest ([`u4-userns-dockerd-full/`](admission/u4-userns-dockerd-full/)).
It used util-linux `unshare` copied into the pod
([`apk-files.txt`](admission/apk-files.txt)), an identity-mapped child user
namespace, and `/dev/net/tun` created through MKNOD. Inside the child user
namespace the process has every capability (`CapEff 000001ffffffffff`).
`dockerd` starts and `docker pull` works through `mirror.gcr.io`. But every
container fails:

```text
failed to adjust OOM score for shim: set shim OOM score: open /proc/1062/oom_score_adj: no such file or directory
```

**runc needs a fresh procfs for every container, and the kernel refuses
it.** `mount -t proc` fails with `permission denied`, because the
container's `/proc` has masked submounts: tmpfs over `/proc/kcore`,
`/proc/keys`, `/proc/timer_list` and `/proc/interrupts`, and read-only
`/proc/sys`, `/proc/bus`, `/proc/fs`, `/proc/irq` and `/proc/sysrq-trigger`
([`mount-checks.txt`](admission/u4-userns-dockerd-full/mount-checks.txt)).
A new sysfs fails the same way. cgroup2 mounts fine.

A fresh procfs needs one of two things, and Warden blocks both:

- **`procMount: Unmasked`**, rejected by `gke-warden-procmount-limitation`.
  It also needs `hostUsers: false`, which `kata-clh` doesn't support.
- **Privileged mode**, rejected by `autogke-disallow-privilege`.

So no `dockerd` that Autopilot admits can run a container in `microvm`.
The VM boundary is there, but the policy in front of it is the same as for
any Autopilot pod.

## Other findings

1. **The `microvm` ComputeClass works on Autopilot.** Google's docs
   disagree on this. The concepts page says microVM "Requires GKE Standard
   nodes with nested virtualization enabled". The how-to page gives the
   ComputeClass and says Autopilot ignores its `nodePoolAutoCreation`
   field. A pod that selected the class got nested-virtualization N4 nodes
   with the `microvm` sandbox.
2. **A new cluster has no `microvm` RuntimeClass.** Before any `microvm`
   node existed, the cluster had only `gvisor`, `linked-runner` and
   `confidential-linked-runner`
   ([`cluster/runtimeclasses.txt`](cluster/runtimeclasses.txt)). Any pod
   with `runtimeClassName: microvm` was rejected
   ([`p0-privileged-before-runtimeclass/apply.txt`](admission/p0-privileged-before-runtimeclass/apply.txt)):

   ```text
   Error from server (Forbidden): error when creating "…/pod.yaml": pods "adm-p0-privileged" is forbidden: pod rejected: RuntimeClass "microvm" not found
   ```

   GKE installs the RuntimeClass when the first `microvm` node joins
   ([`admission/runtimeclass-microvm.yaml`](admission/runtimeclass-microvm.yaml):
   handler `kata-clh`, overhead 250m and 384Mi, add-on
   `sandbox-runtime-class`). It stays after the nodes scale to zero. A pod
   that selects the class without the RuntimeClass does bring up a node,
   but it can't tolerate the sandbox taint. It stays Pending while the
   autoscaler keeps adding nodes: 4 `microvm` nodes in about 2 minutes
   ([`p1-unprivileged-class-only/`](admission/p1-unprivileged-class-only/)).
   A template for a new cluster has to bring up one `microvm` node first.
3. **Internet downloads from `microvm` pods stall through Cloud NAT.** TCP
   connects and small responses arrive, but larger ones time out: the
   Alpine CDN, www.google.com and Docker Hub. It happens with or without
   the metadata NetworkPolicy. Plain pods in the same namespace download
   fine. Google endpoints over Private Google Access worked from `microvm`
   (`mirror.gcr.io`, `storage.googleapis.com`, `us-docker.pkg.dev`), so the
   probes pulled images through `mirror.gcr.io`
   ([`admission/egress/`](admission/egress/)). Autopilot gives no node
   access, so the cause wasn't isolated here. On Standard, the same
   symptom on the same node image (COS on N4) was traced to hardware GRO on
   the node's NIC. **It may be the same cause**, and Autopilot offers no
   way to apply that workaround.
4. **The guest is a VM.** In every admitted `microvm` pod,
   `/sys/class/dmi/id/product_name` is `cloud-hypervisor` and `uname -r` is
   `6.6.94-g7b99f7ef5fbf`. In the plain workspace on the `n4` class, it's
   `Google Compute Engine` and `6.18.60+`, the node's kernel
   ([`l4-template/plain-ssh.txt`](admission/l4-template/plain-ssh.txt)).
   `Seccomp: 0` in the guest, even with the RuntimeDefault profile, matches
   Google's note that seccomp isn't supported inside `microvm`.
5. **The metadata NetworkPolicy** at first blocked in-cluster traffic from
   `microvm` pods too. With Dataplane V2, an `ipBlock` with `except` doesn't
   match cluster endpoints. The fixed policy adds `namespaceSelector: {}`
   egress and port 53 ([`cluster/microvm-netpol.yaml`](cluster/microvm-netpol.yaml)).
6. **The control plane came up open.** This Autopilot cluster's public
   endpoint had no authorized networks set, unlike the Standard cluster.
   The run limited it to the test client.

## Security shape

No suite ran, so there's no `security-shape.txt`. From the admitted probes:

- Autopilot allows only these added capabilities: AUDIT_WRITE, CHOWN,
  DAC_OVERRIDE, FOWNER, FSETID, KILL, MKNOD, NET_BIND_SERVICE, NET_RAW,
  SETFCAP, SETGID, SETPCAP, SETUID, SYS_CHROOT and SYS_PTRACE.
- Warden applies the same rules to `microvm` pods as to any other pod. The
  per-pod VM doesn't relax them.
- No node changes are possible, so the Standard GRO workaround can't be
  applied.

## Compared with EKS

| | GKE Autopilot, `microvm` | EKS Auto Mode, Nitro Sandboxes ([`nitro-sandbox-eks-auto`](../nitro-sandbox-eks-auto/findings.md)) |
|---|---|---|
| Per-pod VM | yes, Cloud Hypervisor | yes, `c6a.enclave` |
| Privileged pod in the VM | rejected by Warden | admitted |
| Levels 1 to 3 | not run (no container starts) | 20 of 20 |
| Level 4 | not run (template rejected) | 21 to 24 pass |
| RuntimeClass on a new cluster | appears with the first `microvm` node | present from the start |
| Internet downloads from the VM | stall through Cloud NAT | work |

- **This is the main difference between the two clouds' Tier D.** Both
  managed Kubernetes services give each pod its own VM. EKS Auto Mode lets
  a privileged container run inside it. GKE Autopilot applies its normal
  pod policy and rejects it.
- On both clouds, Pod Security `baseline` and `restricted` would reject a
  privileged pod anyway. On EKS that's a namespace setting the customer
  controls. On Autopilot, Warden's rules aren't.

## Not measured

- An allowlisted privileged workload. Autopilot can admit privileged pods
  that Google allowlists, which wasn't tried.
- The cause of the Cloud NAT stall.
- `microvm` on Autopilot with C4 nodes.
