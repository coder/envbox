#!/usr/bin/env bash
# Builds a partial Alpine v3.20 package mirror with the signed upstream
# APKINDEX files and only the packages the common-utils Feature installs.
set -euo pipefail
out="$1"
pkgs="bash openssh-client bash-completion gnupg procps lsof htop net-tools psmisc curl wget rsync ca-certificates unzip xz zip nano vim less jq libgcc libstdc++ krb5-libs libintl lttng-ust tzdata userspace-rcu zlib sudo coreutils sed grep which ncdu shadow strace bubblewrap slirp4netns util-linux iptables socat mandoc man-pages git"
docker run --rm -v "$out:/out" docker.io/library/alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc sh -euc "
apk update >/dev/null
mkdir -p /out/pkgs /out/v3.20/main/x86_64 /out/v3.20/community/x86_64
apk fetch -R -o /out/pkgs $pkgs >/dev/null
for r in main community; do
  wget -q -O /out/v3.20/\$r/x86_64/APKINDEX.tar.gz https://dl-cdn.alpinelinux.org/alpine/v3.20/\$r/x86_64/APKINDEX.tar.gz
  cp /out/pkgs/*.apk /out/v3.20/\$r/x86_64/
done
rm -rf /out/pkgs
"
du -sh "$out"; ls "$out/v3.20/main/x86_64" | wc -l
