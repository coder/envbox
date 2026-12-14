# Runs dockerd as root inside a child user namespace (identity map 0..65535,
# written by root in the pod, which holds CAP_SETUID and CAP_SETGID), with its
# own mount and cgroup namespaces. No privileged, no added capabilities
# beyond Autopilot's default set. /var/lib/docker is a memory emptyDir (a
# tmpfs in the microVM guest; overlayfs can't use virtio-fs as upper).
# Networking: the pod's netns belongs to the initial user namespace, so
# dockerd can't create bridges or iptables rules: --bridge=none --iptables=false.
set -x
apk add --no-cache util-linux-misc >/dev/null
exec unshare --user --map-users=0:0:65536 --map-groups=0:0:65536 --mount --cgroup --propagation private --fork -- sh -c '
  set -x
  grep -E "^Cap(Eff|Bnd)" /proc/self/status
  cat /proc/self/uid_map
  mount -t tmpfs tmpfs /run && mkdir -p /run/dind && echo tmpfs-mount-ok
  mount -t cgroup2 cgroup2 /sys/fs/cgroup 2>&1 && echo cgroup2-mount-ok
  exec dockerd --host=unix:///var/run/docker.sock --bridge=none --iptables=false --ip6tables=false --storage-driver=overlay2
'
