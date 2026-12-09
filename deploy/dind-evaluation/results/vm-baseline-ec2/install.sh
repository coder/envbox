set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# Docker Engine from Docker's apt repository (docs.docker.com/engine/install/ubuntu).
apt-get update -qq
apt-get install -y -qq ca-certificates curl python3 >/dev/null
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
. /etc/os-release
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" > /etc/apt/sources.list.d/docker.list
apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
usermod -aG docker ubuntu
# kind and the devcontainer CLI, as for every other candidate.
curl -fsSLo /usr/local/bin/kind https://kind.sigs.k8s.io/dl/v0.33.0/kind-linux-amd64
chmod +x /usr/local/bin/kind
mkdir -p /opt/node
curl -fsSL https://nodejs.org/dist/v22.23.5/node-v22.23.5-linux-x64.tar.xz | tar -xJ --strip-components=1 -C /opt/node
ln -sf /opt/node/bin/node /opt/node/bin/npm /opt/node/bin/npx /usr/local/bin/
/opt/node/bin/npm install -g @devcontainers/cli@0.87.0 >/dev/null 2>&1
ln -sf /opt/node/bin/devcontainer /usr/local/bin/devcontainer
echo "--- versions"
docker version --format 'docker {{.Server.Version}}, containerd {{range .Server.Components}}{{if eq .Name "containerd"}}{{.Version}}{{end}}{{end}}'
docker compose version; docker buildx version; kind version; devcontainer --version; node --version
uname -r; . /etc/os-release; echo "$PRETTY_NAME"; nproc; grep MemTotal /proc/meminfo
