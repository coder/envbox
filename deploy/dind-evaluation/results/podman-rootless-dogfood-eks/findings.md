# Rootless Podman on dogfood EKS

- **Run date:** 2026-12-04
- **Workspace:** dogfood `podman-rootless` template, described as "Rootless
  Podman on EKS (Bangkok) without privileged pods". Default 50 GB disk.
- **Node kernel:** `6.18.56-125.164.amzn2023` (AL2023 EKS node)
- **Engine:** Podman 5.7.0 with crun 1.21. Docker CLI 29.9.3 and Docker
  Compose v5.7.0 talk to Podman through its Docker-compatible API.
- **Commands:**
  - `ENGINE=docker ./run-suite.sh -k -c -o results/podman-rootless-docker-cli`
  - `ENGINE=podman ./run-suite.sh -k -c -o results/podman-rootless-podman-cli`

  `-c` runs every level even after a failure, so builds and Compose were
  still tested. kind was installed into `~/bin` for the run.
- **Raw output:** [`docker-cli/`](docker-cli/), [`podman-cli/`](podman-cli/)

## Result

The Docker CLI and the Podman CLI give the same results: 12 of 17 checks
pass with the Docker CLI, and 11 of 16 with the Podman CLI (Buildx is
Docker-only).

| Level | Passed | Failed |
|---|---|---|
| 1. Docker commands | engine reachable, pull, run, outbound network, detached container, exec, published port, named volume | **memory limit, CPU limit, network isolation** |
| 2. Image builds | build, multi-stage build, run built image, Buildx | none |
| 3. Compose and kind | none | **Compose networking, kind** |

Containers run and images build. The failures come from the template
running Podman with isolation features turned off, because the pod lacks
what those features need.

## Root causes

The template's `/etc/containers/containers.conf` sets `netns="host"`,
`userns="host"`, `cgroupns="host"`, and `cgroups="disabled"`. That's the
usual setup for Podman inside an unprivileged container. It exists because
of two limits of the pod:

1. **No `/dev/net/tun`.** Rootless Podman's network tools (`pasta`,
   `slirp4netns`) need it to give each container its own network.
   `podman run --network slirp4netns` fails with
   `open("/dev/net/tun"): No such file or directory`, and `pasta` isn't
   installed. As a result:
   - Nested containers share the workspace's network namespace (the same
     `net:[...]` ID). They have no network isolation from each other or
     from the workspace, and two containers can't listen on the same port.
   - "Published ports" pass only because the container already listens on
     the workspace's own network.
   - Compose fails because it can't create its project network
     (`setting up Pasta: could not find pasta`).
2. **No cgroup delegation.** `/sys/fs/cgroup` is read-only and no
   controllers are delegated to the pod. As a result:
   - **Resource limits are silently ignored.** A container started with
     `--memory 32m` sees the pod's 8 GiB limit and allocated 200 MB without
     being killed. `--cpus 0.5` shows the pod's 4-CPU quota.
   - kind fails: rootless kind needs systemd cgroup delegation
     (`Delegate=yes`).

Fixing either one needs a change outside the workspace:

- a device plugin or similar to expose `/dev/net/tun` (and `/dev/fuse`, if
  storage needs it);
- cgroup delegation or a writable cgroup namespace for the pod.

Both are node-level or cluster-level changes, which moves a fully working
rootless Podman from Tier D (locked down) to Tier B (node access).

## Security shape

From [`docker-cli/security-shape.txt`](docker-cli/security-shape.txt):

- The pod is not privileged. Its capability bounding set is the
  container-runtime default (`a80425fb`).
- The workspace user is uid 1000 with no effective capabilities, but **has
  passwordless `sudo`** to root, which then has the default capability set.
- **No seccomp filter** on the workspace process (the pod runs
  `Unconfined`).
- No user namespace for the pod itself. Rootless Podman creates its own user
  namespace for containers (subuid range `100000:65536`).
- No `/dev/kvm`, `/dev/fuse`, `/dev/net/tun`, or `/dev/kmsg`. Overlay storage
  works without `/dev/fuse`, using the kernel's unprivileged overlayfs.

TODO: confirm the pod spec with the template owner (security context,
seccomp profile, AppArmor, Pod Security level of the namespace).

## Not measured yet

- Workspace startup time (create to agent Ready). The template build took
  24 s to apply on first create, but agent readiness wasn't timed.
- Whether installing `pasta` alone is enough. This is likely not the case,
  because `pasta` also needs `/dev/net/tun`.
- A variant with `/dev/net/tun` and cgroup delegation on a node pool we can
  change (Tier B).
- Devcontainers, GKE, air-gapped.
