#!/bin/bash
# Show that the loaded module and the tools are the ones just built.
set -e
f=$(modinfo -n zfs)
echo "module: $f"
case $f in
*/extra/*) ;;
*) echo "the loaded zfs module is not this tree's"; exit 1 ;;
esac
echo "loaded version: $(cat /sys/module/zfs/version)"
echo "zpool: $(command -v zpool) $(zpool version | tr '\n' ' ')"
test "$(command -v zpool)" = /usr/sbin/zpool
