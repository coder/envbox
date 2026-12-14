# CORE-872 air-gap check: docker:29.9.2-dind with the suite's tools baked in,
# because the cluster can't reach Alpine's package mirrors, npm or GitHub.
FROM docker.io/library/docker:29.9.2-dind@sha256:9e79b879b177fbd72c34376a3dd3d91747da5db49e1f560f76aea59561471977
RUN apk add --no-cache bash curl python3 nodejs npm coreutils e2fsprogs \
 && npm install -g --no-audit --no-fund @devcontainers/cli@0.87.0 \
 && npm cache clean --force
COPY kind /usr/local/bin/kind.real
COPY kind-wrapper.sh /usr/local/bin/kind
RUN chmod 0755 /usr/local/bin/kind /usr/local/bin/kind.real && kind version && devcontainer --version
