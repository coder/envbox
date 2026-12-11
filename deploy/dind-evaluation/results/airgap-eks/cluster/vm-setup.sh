#!/bin/bash
# Installs Docker and the suite's tools in the Ubuntu 24.04 guest from
# /opt/airgap, with no network access beyond the cluster.
set -euo pipefail
cd /opt/airgap
echo 'deb [trusted=yes] file:/opt/airgap/debs ./' >/etc/apt/sources.list.d/airgap.list
apt_opts=(-o Dir::Etc::sourcelist=/etc/apt/sources.list.d/airgap.list -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0)
apt-get "${apt_opts[@]}" update -qq
DEBIAN_FRONTEND=noninteractive apt-get "${apt_opts[@]}" install -y -qq --no-install-recommends docker.io docker-buildx docker-compose-v2 >/dev/null
systemctl enable --now docker
usermod -aG docker ubuntu
mkdir -p /opt/node && tar -xJf node-*-linux-x64.tar.xz -C /opt/node --strip-components=1
ln -sf /opt/node/bin/node /usr/local/bin/node
ln -sf /opt/node/bin/npm /usr/local/bin/npm
printf '#!/bin/sh\nexec /opt/node/bin/node /opt/airgap/dccli/node_modules/@devcontainers/cli/devcontainer.js "$@"\n' >/usr/local/bin/devcontainer
install -m 0755 kind /usr/local/bin/kind.real
install -m 0755 kind-wrapper.sh /usr/local/bin/kind
chmod 0755 /usr/local/bin/devcontainer
docker version --format 'docker {{.Server.Version}}'; docker compose version; docker buildx version; kind version; devcontainer --version; node --version
