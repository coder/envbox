# Air-gapped EKS: Kata QEMU and KubeVirt with a private mirror

- **Run date:** 2026-12-11
- **Question:** can the two VM-based options run the suite when the nodes
  have no route to the internet, and what has to be mirrored, rewritten or
  prepared for that?
- **Cluster:** a throwaway eksctl fully private cluster (`privateCluster`),
  EKS 1.36.7, in us-east-2 ([`cluster/cluster.tmpl.yaml`](cluster/cluster.tmpl.yaml)).
  The VPC has private subnets only: no internet gateway, no NAT gateway.
  eksctl created VPC endpoints for S3 (gateway), ECR (`api`, `dkr`), EC2 and
  STS. One managed node group of two `c8i.2xlarge` nodes (Amazon Linux 2023,
  kernel 6.18.65, containerd 2.3.7) with nested virtualization from a launch
  template ([`cluster/lt-nested-virt.json`](cluster/lt-nested-virt.json)).
  EBS CSI uses IRSA through the STS endpoint. The public API endpoint was
  opened to one workstation `/32` only, so `kubectl`, `helm` and `virtctl`
  could drive the cluster. The cluster was deleted after the run.
- **Mirror:** private ECR in the same account and region, reached through
  the ECR and S3 endpoints. Everything was copied by digest with `crane`
  (images for `linux/amd64`, OCI artifacts as they are):
  [`sources.tsv`](sources.tsv) is the list prepared before the run, and
  [`images.tsv`](images.tsv) has the source and mirrored digests (32
  repositories).
- **Kata:** kata-deploy 4.4.0, Helm chart pulled from the mirror as an OCI
  artifact, QEMU shim only
  ([`cluster/kata-values.rendered.yaml`](cluster/kata-values.rendered.yaml)).
  Guest kernel 6.18.62. The suite runs in a privileged dind pod (Option A
  shape, 4 vCPU, 8 GiB, 30 GiB EBS block volume for `/var/lib/docker`)
  built from `docker:29.9.2-dind` with the suite's tools baked in, because
  the pod can't reach Alpine's package mirrors or npm
  ([`cluster/dind-suite.Dockerfile`](cluster/dind-suite.Dockerfile)):
  Docker 29.9.2, devcontainer CLI 0.87.0, kind v0.33.0, Node v24.24.0.
- **KubeVirt:** KubeVirt v1.10.0 and CDI v1.67.0, every image from the
  mirror. A plain `VirtualMachine` (no Coder), 4 cores, 8 GiB, Ubuntu 24.04
  cloud image (kernel 6.8.0-147) imported by CDI from a presigned URL for a
  private S3 bucket (through the S3 gateway endpoint, sha256 checked).
  cloud-init fetched a tools bundle the same way and installed Docker
  29.1.3, Compose 2.40.3, buildx 0.30.1, kind v0.33.0, Node v22.23.4 and
  devcontainer CLI 0.87.0 from local `.deb` files and tarballs
  ([`cluster/vm-setup.sh`](cluster/vm-setup.sh),
  [`cluster/kubevirt-vm.tmpl.yaml`](cluster/kubevirt-vm.tmpl.yaml)). The
  suite runs in the VM over `virtctl ssh`.
- **Suite:** `run-suite.sh -k -c` as of this run (20 scored checks; the
  first row of `results.jsonl` is the non-scored `workspace-context` record,
  empty here because no Coder workspace was used). Coder and Level 4 were
  out of scope.

## Modes

Every mode points the suite's image and Feature variables at the mirror.

| Mode | `ALPINE_IMAGE` | Kind node image | Other preparation |
|---|---|---|---|
| `mirror` | mirrored `alpine:3.20` | kind default (`docker.io`) | none |
| `prep` | `alpine-apkmirror:3.20`: `alpine:3.20` with `/etc/apk/repositories` pointed at an in-cluster partial Alpine mirror ([`cluster/alpine-apkmirror.Dockerfile`](cluster/alpine-apkmirror.Dockerfile), [`cluster/apk-mirror.tmpl.yaml`](cluster/apk-mirror.tmpl.yaml), [`cluster/build-apk-mirror.sh`](cluster/build-apk-mirror.sh)) | `KIND_NODE_IMAGE` = mirrored `kindest/node:v1.37.0`, passed by a `kind` wrapper ([`cluster/kind-wrapper.sh`](cluster/kind-wrapper.sh)) | `docker/dockerfile:1.4` pulled from the mirror and tagged as `docker/dockerfile:1.4` |
| `prep-final` | as `prep` | as `prep` | no `docker/dockerfile:1.4` pre-pull; `containers.dev` mapped to `127.0.0.1` in `/etc/hosts` |

`NGINX_IMAGE` is the mirrored `nginx:1.27-alpine` and
`DEVCONTAINER_FEATURE` is the mirrored
`ghcr.io/devcontainers/features/common-utils:2` in every mode.
`prep-final` was added during the run after two desk findings turned out
different on the cluster (see "Desk findings").

## Results

| Runtime | Mode | Passed | Failing checks |
|---|---|---|---|
| Kata QEMU | `mirror` | 17/20 | `outbound-network`, `devcontainer-feature-build`, `kind-create-cluster-kmsg-workaround` |
| Kata QEMU | `prep` | 19/20 | `outbound-network` |
| Kata QEMU | `prep-final` | 19/20 | `outbound-network` |
| KubeVirt | `mirror` | 17/20 | `outbound-network`, `devcontainer-feature-build`, `kind-create-cluster` |
| KubeVirt | `prep` | 19/20 | `outbound-network` |
| KubeVirt | `prep-final` | 19/20 | `outbound-network` |

Per run: `<runtime>/<mode>/results.jsonl`, `security-shape.txt`,
`suite.log` and `versions.txt` ([`kata-qemu/`](kata-qemu/),
[`kubevirt/`](kubevirt/)). The Kata suite pod was Ready in 20 to 22 s in
each mode (`timing.txt`).

Why the checks failed:

- `outbound-network` (all runs): `wget http://example.com` times out. This
  is the air gap working, and it can't pass by design.
- `devcontainer-feature-build` (`mirror`): the common-utils Feature runs
  `apk add`, which can't reach `dl-cdn.alpinelinux.org`
  ([`evidence/repro-syntax-line-and-apk.txt`](evidence/repro-syntax-line-and-apk.txt):
  `curl (no such package)` after 2 minutes). It passes with the package
  mirror (`prep`: 10.9 to 17.0 s).
- `kind-create-cluster` (`mirror`): kind pulls
  `kindest/node:v1.37.0@sha256:...` from `registry-1.docker.io`, which times
  out. It passes with the node image from the mirror (`prep`: 44 to 46 s).
  Kata's check name has the `kmsg-workaround` suffix because the Kata pod
  has no `/dev/kmsg`.

Timing that only shows in the air gap: `devcontainer-up-image` takes 135 to
138 s in `mirror` and `prep`, against 0.9 to 1.9 s in `prep-final`. The
devcontainer CLI fetches
`https://containers.dev/static/devcontainer-control-manifest.json` before
each `up`. The result is cached in `/tmp/devcontainercli-<user>/` for 5
minutes. With no route out, the CLI waits for the TCP connect timeout and
then carries on with an empty manifest, so the check still passes. Each
fresh suite run is the first `up` after more than 5 minutes, so each pays
the wait. Mapping `containers.dev` to `127.0.0.1` makes the fetch fail at
once ([`evidence/repro-control-manifest.txt`](evidence/repro-control-manifest.txt):
135.44 s without it, 0.54 s with it).

## Desk findings checked on the cluster

| Desk finding | Verdict | Evidence |
|---|---|---|
| The suite has no kind node image variable | Confirmed | `mirror`: kind pulls `kindest/node` from `docker.io` and fails; `prep` needs the `kind` wrapper with `KIND_NODE_IMAGE` |
| devcontainer CLI 0.87.0 adds `# syntax=docker/dockerfile:1.4`, which pulls from `docker.io` | Refuted for Docker 23 and later | The CLI omits the directive when the engine is 23.0.0 or newer (its CHANGELOG, 0.80.3). `prep-final` has no `docker/dockerfile` image anywhere and the Feature build passes on both runtimes. A Dockerfile that does carry the line fails after 30 s with `failed to resolve source metadata for docker.io/docker/dockerfile:1.4` ([`evidence/repro-syntax-line-and-apk.txt`](evidence/repro-syntax-line-and-apk.txt)), so it matters only for older engines |
| The common-utils Feature needs a package mirror | Confirmed | `mirror` fails at `apk add`; `prep` passes with the partial Alpine mirror |
| kata-deploy overrides every image in Helm values; `kubectlImage` defaults to `kubectl:latest`, so pin it | Confirmed | Three values (`image`, `kubectlImage`, `job.dispatcherImage`) put every rendered image on the mirror, hooks included. A `kubectlImage.reference` that contains `@sha256:` is used as is, so the mirrored digest pins it ([`evidence/registry-fields.txt`](evidence/registry-fields.txt)) |
| KubeVirt has `imageRegistry` | Confirmed, not needed | `kubectl explain kubevirt.spec` lists `imageRegistry` and `imageTag`. With neither set, virt-operator derives the registry from its own image: status shows `observedKubeVirtRegistry` = the mirror |
| CDI has no registry field (rewrite the operator image and 7 `*_IMAGE` env vars) | Confirmed | `kubectl explain cdi.spec` has no registry field. The operator image and `CONTROLLER_IMAGE`, `IMPORTER_IMAGE`, `CLONER_IMAGE`, `OVIRT_POPULATOR_IMAGE` (the importer image), `APISERVER_IMAGE`, `UPLOAD_SERVER_IMAGE` and `UPLOAD_PROXY_IMAGE` were rewritten with `sed`; all CDI pods pulled from the mirror |

## What had to be mirrored or rewritten

- **Images:** 28 sources prepared ahead ([`sources.tsv`](sources.tsv)) plus
  2 found on the cluster: virt-operator v1.10.0 also deploys
  `virt-template-apiserver` and `virt-template-controller` v0.3.0, which
  aren't in the release's image list. They sat in `ImagePullBackOff`, and
  KubeVirt stayed not `Available`, until they were mirrored (15 minutes
  lost; [`evidence/install-timeline.txt`](evidence/install-timeline.txt)).
  Plus 2 local builds (`dind-suite`, `alpine-apkmirror`). The final pod
  image list has no image outside a private ECR registry: 22 from the
  mirror, 30 from the EKS add-on registry (VPC CNI, CoreDNS, kube-proxy,
  EBS CSI, metrics-server), which the ECR endpoint serves
  ([`evidence/registry-fields.txt`](evidence/registry-fields.txt),
  [`evidence/pod-images.tsv`](evidence/pod-images.tsv)).
- **Helm chart:** kata-deploy 4.4.0 as an OCI artifact in ECR.
- **Manifests:** KubeVirt operator image and `VIRT_OPERATOR_IMAGE`; CDI
  operator image and its 7 `*_IMAGE` env vars (`sed` on the release
  manifests, [`scripts/install.sh`](scripts/install.sh)). virt-operator's
  control-plane node affinity was removed as on earlier EKS runs
  ([`scripts/patch-operator.py`](scripts/patch-operator.py)).
- **Files outside a registry:** the Ubuntu cloud image and the VM tools
  bundle (`.deb` files for Docker, Compose and buildx; Node tarball; kind;
  devcontainer CLI `node_modules`) in a private S3 bucket, fetched with
  presigned URLs through the S3 gateway endpoint. A partial Alpine mirror
  (160 packages plus the signed upstream `APKINDEX` files) served by an
  nginx pod in the cluster.
- **Tools baked in:** the Kata suite image carries bash, curl, Python,
  Node, the devcontainer CLI and kind, because `apk add` and `npm install`
  at run time aren't possible.
- **Workspace-side tweaks:** `KIND_NODE_IMAGE` through a `kind` wrapper;
  `containers.dev` mapped to `127.0.0.1` (optional, saves about 135 s per
  first dev container start).

## Egress proof

[`evidence/egress-evidence.txt`](evidence/egress-evidence.txt), taken from
the AWS API and from a plain (runc) pod on a node:

- Route tables: each private subnet has only the VPC-local route and the S3
  prefix list through the gateway endpoint. The main table has only the
  local route. No internet gateway and no NAT gateway in the VPC.
- VPC endpoints: S3 (gateway), `ecr.dkr`, `ecr.api`, `ec2`, `sts`
  (interface).
- From the pod: `https://example.com`, `registry-1.docker.io`, `ghcr.io`,
  `quay.io`, `dl-cdn.alpinelinux.org` and `registry.npmjs.org` all time out
  after 10 s (`curl` exit 28). DNS still resolves public names (`getent
  hosts registry-1.docker.io`), so the block is routing, not DNS.
- The mirror answers through the endpoint: `https://MIRROR/v2/` returns
  401 (reachable, auth required), and the pod's own image came from it.
- Inside both runtimes, the suite's `outbound-network` check fails in every
  mode, and the `mirror`-mode failures show direct pulls from `docker.io`
  and fetches from `dl-cdn.alpinelinux.org` timing out.

## Notes

- The run scripts are in [`scripts/`](scripts/). They expect the private
  working layout they were written in (for example the KubeVirt and CDI
  release manifests next to them), so read them as a record of the steps,
  not as a ready tool.
- eksctl's last step on a fully private cluster turns the public endpoint
  off; it was turned back on for the workstation `/32` with
  `aws eks update-cluster-config`.
- `virtctl` v1.10.0 has no `--local-ssh` flag: local `ssh` is the default,
  and options go through `-t` / `--local-ssh-opts`, once per option.
- Presigned S3 URLs signed with SSO role credentials stop working when the
  credentials expire, whatever `--expires-in` says. The VM import here
  finished long before that.
