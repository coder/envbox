#!/bin/bash
# Loop-backed devmapper thin pool for containerd's devmapper snapshotter
# (Kata with Firecracker). Idempotent: creates the sparse files on first
# boot, and re-attaches them and reloads the pool on later boots.
set -euo pipefail
dir=/var/lib/containerd/devmapper
pool=devpool
modprobe dm_thin_pool
mkdir -p "$dir"
if dmsetup info "$pool" >/dev/null 2>&1; then exit 0; fi
[ -f "$dir/data" ] || truncate -s 60G "$dir/data"
[ -f "$dir/meta" ] || truncate -s 6G "$dir/meta"
data_dev=$(losetup -j "$dir/data" -O NAME -n | head -n1)
[ -n "$data_dev" ] || data_dev=$(losetup --find --show "$dir/data")
meta_dev=$(losetup -j "$dir/meta" -O NAME -n | head -n1)
[ -n "$meta_dev" ] || meta_dev=$(losetup --find --show "$dir/meta")
sectors=$(( $(blockdev --getsize64 "$data_dev") / 512 ))
# 128 sectors (64 KiB) per block, low-water mark 32768 blocks.
dmsetup create "$pool" --table "0 $sectors thin-pool $meta_dev $data_dev 128 32768"
dmsetup status "$pool"
