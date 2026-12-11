#!/bin/bash
# The loaded zfs module must be the one this tree built, not the one
# the runner image ships.
set -eux
f=$(modinfo -n zfs)
echo "loaded $f version $(cat /sys/module/zfs/version)"
case $f in */extra/*) ;; *) echo "not the module from this tree"; exit 1;; esac
test "$(cat /sys/module/zfs/srcversion)" = "$(modinfo -F srcversion module/zfs.ko)"
test -e /sys/module/zfs/parameters/zfs_zoned_enabled
