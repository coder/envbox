# dockerd as root inside a child user namespace (map 0..65535 written by the
# pod's root, which has CAP_SETUID and CAP_SETGID in Autopilot's default
# set), with a private mount namespace. Busybox only (internet egress from
# microvm pods through Cloud NAT stalls, so no apk). /var/lib/docker is a
# memory emptyDir (tmpfs in the guest). Socket at /tmp/docker.sock so
# kubectl exec (outside the mount namespace) can reach it. The pod's netns
# belongs to the initial user namespace: --bridge=none --iptables=false.
# Docker Hub images through mirror.gcr.io.
set -x
unshare -U -m --propagation private sh -c '
  until [ -n "$(cat /proc/self/uid_map)" ]; do sleep 0.1; done
  set -x
  cat /proc/self/uid_map; grep -E "^Cap(Eff|Bnd)" /proc/self/status
  mount -t tmpfs tmpfs /run && echo tmpfs-mount-ok
  mount -o remount,rw /sys/fs/cgroup 2>&1 && echo cgroup-remount-ok
  exec dockerd --host=unix:///tmp/docker.sock --bridge=none --iptables=false --ip6tables=false --storage-driver=overlay2 --registry-mirror=https://mirror.gcr.io
' &
pid=$!
sleep 0.5
echo "0 0 65536" > /proc/$pid/uid_map && echo "0 0 65536" > /proc/$pid/gid_map && echo maps-written
wait $pid
