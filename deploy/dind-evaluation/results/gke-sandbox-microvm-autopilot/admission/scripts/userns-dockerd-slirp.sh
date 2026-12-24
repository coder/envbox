# dockerd as root inside a child user namespace with its own mount, cgroup,
# network and PID namespaces, in the docker:dind-rootless image run as root
# (it has util-linux unshare and slirp4netns). No privileged, no capability
# beyond Autopilot's default set (MKNOD for /dev/net/tun; SETUID and SETGID
# to write the identity map 0..65535). The netns belongs to the child
# userns, so dockerd can make its bridge and iptables rules there;
# slirp4netns (started from the pod's root, owner of the child userns)
# gives it outbound connectivity. /var/lib/docker is a memory emptyDir.
# Docker Hub images through mirror.gcr.io (Cloud NAT egress from microvm
# pods stalls; Google endpoints over Private Google Access work).
set -x
mkdir -p /dev/net && [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200
ls -l /dev/net/tun
unshare --user --mount --cgroup --net --pid --fork --propagation private sh -c '
  until [ -n "$(cat /proc/self/uid_map)" ]; do sleep 0.1; done
  until ip link show tap0 >/dev/null 2>&1; do sleep 0.1; done
  set -x
  cat /proc/self/uid_map; grep -E "^Cap(Eff|Bnd)" /proc/self/status
  mount -t tmpfs tmpfs /run && echo tmpfs-mount-ok
  mount -t cgroup2 cgroup2 /sys/fs/cgroup && echo cgroup2-mount-ok
  mkdir -p /sys/fs/cgroup/init && echo $$ > /sys/fs/cgroup/init/cgroup.procs
  sed -e "s/ / +/g" -e "s/^/+/" /sys/fs/cgroup/cgroup.controllers > /sys/fs/cgroup/cgroup.subtree_control; cat /sys/fs/cgroup/cgroup.subtree_control
  mount -t proc proc /proc && echo proc-mount-ok
  mount -t sysfs sysfs /sys 2>&1 && echo sysfs-mount-ok; mount -t cgroup2 cgroup2 /sys/fs/cgroup 2>/dev/null
  ip addr show tap0
  exec dockerd --host=unix:///tmp/docker.sock --registry-mirror=https://mirror.gcr.io --storage-driver=overlay2 --mtu=1400
' &
pid=$!
until [ -e /proc/$pid/ns/user ] && [ "$(readlink /proc/$pid/ns/user)" != "$(readlink /proc/self/ns/user)" ]; do sleep 0.1; done
# The forked child (PID 1 of the new PID ns) is the process to map.
sleep 0.5
child=$(cat /proc/$pid/task/$pid/children | awk "{print \$1}")
[ -n "$child" ] || child=$pid
echo "0 0 65536" > /proc/$pid/uid_map && echo "0 0 65536" > /proc/$pid/gid_map && echo "maps-written for $pid (child $child)"
slirp4netns --configure --mtu=1400 --disable-host-loopback $pid tap0 &
wait $pid
