# dockerd as root inside a child user namespace with its own mount, cgroup,
# network and PID namespaces (util-linux unshare, copied in as .apk files:
# the image's unshare is busybox, and microvm pods can't reach the Alpine
# CDN through Cloud NAT). docker:dind-rootless image run as root (it has
# slirp4netns). No privileged; capabilities are Autopilot's default set:
# MKNOD for /dev/net/tun, SETUID and SETGID to write the identity map
# 0..65535 for the child. The netns belongs to the child userns, so dockerd
# makes its bridge and iptables rules there; slirp4netns, run by the pod's
# root (owner of the child userns), gives it outbound connectivity.
# /var/lib/docker is a memory emptyDir (tmpfs in the guest). Docker Hub
# images through mirror.gcr.io. Socket at /tmp/docker.sock (visible from
# kubectl exec).
until [ -f /tmp/go ]; do sleep 1; done
set -x
apk add --no-network --allow-untrusted /tmp/apk/*.apk >/dev/null && which unshare && unshare --version
mkdir -p /dev/net && { [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200; }
unshare --user --mount --cgroup --net --pid --fork --propagation private sh -c '
  until [ -n "$(cat /proc/self/uid_map)" ]; do sleep 0.1; done
  until ip link show tap0 >/dev/null 2>&1; do sleep 0.1; done
  set -x
  cat /proc/self/uid_map; grep -E "^Cap(Eff|Bnd)" /proc/self/status
  mount -t proc proc /proc && echo proc-mount-ok
  mount -t tmpfs tmpfs /run && echo tmpfs-run-ok
  mount -t sysfs sysfs /sys && echo sysfs-mount-ok
  mount -t cgroup2 cgroup2 /sys/fs/cgroup && echo cgroup2-mount-ok
  mkdir -p /sys/fs/cgroup/init && echo 1 > /sys/fs/cgroup/init/cgroup.procs
  for c in $(cat /sys/fs/cgroup/cgroup.controllers); do echo "+$c" > /sys/fs/cgroup/cgroup.subtree_control; done
  cat /sys/fs/cgroup/cgroup.subtree_control
  ip addr show tap0; ip route
  exec dockerd --host=unix:///tmp/docker.sock --registry-mirror=https://mirror.gcr.io --storage-driver=overlay2 --mtu=1400
' &
pid=$!
until [ "$(readlink /proc/$pid/ns/user)" != "$(readlink /proc/self/ns/user)" ]; do sleep 0.1; done
echo "0 0 65536" > /proc/$pid/uid_map && echo "0 0 65536" > /proc/$pid/gid_map && echo "maps-written for $pid"
child=$(cat /proc/$pid/task/$pid/children)
echo "netns child pid $child"
slirp4netns --configure --mtu=1400 --disable-host-loopback --userns-path=/proc/$child/ns/user $child tap0 &
wait $pid
