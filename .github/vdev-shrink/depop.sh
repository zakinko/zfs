#!/bin/bash
#
# Storage element depopulation, by hand, on loop devices.  No fake disk
# here implements GET PHYSICAL ELEMENT STATUS or REMOVE ELEMENT AND
# TRUNCATE, so losing one surface is modelled by truncating the file
# behind one loop device and telling the kernel its new size.
#
# depop_one <pool> <top vdev> <loop dev> <bytes lost>
#   1. size_limit so that the vdev fits on the shorter device
#   2. offline the device
#   3. truncate it (the REMOVE ELEMENT AND TRUNCATE step)
#   4. online it; the next config sync writes L2/L3 at the new end
#   5. resilver what it missed
#
set -u
W=/var/tmp/vdev-shrink-depop
mkdir -p $W
run() { echo "# $*"; "$@" 2>&1; echo "[rc=$?]"; }
labels() { zdb -l "$1" 2>&1 | grep -E '^ *(LABEL|failed to (read|unpack))' ; }
loops=()
cleanup() {
	zpool destroy -f dptank 2>/dev/null
	for l in "${loops[@]}"; do losetup -d $l 2>/dev/null; done
	rm -rf $W
}
trap cleanup EXIT

S=$((2048 * 1024 * 1024))
LOST=$((512 * 1024 * 1024))
for i in 0 1 2; do
	truncate -s $S $W/f$i
	loops+=($(losetup -f --show $W/f$i))
done
run zpool create -f -o ashift=12 dptank raidz1 ${loops[@]}
run zfs create -o compression=off dptank/d
run dd if=/dev/urandom of=/dptank/d/f bs=1M count=300 status=none
sum=$(sha256sum /dptank/d/f | cut -d' ' -f1)
run zpool sync dptank

# 1. The new size of each child, less the 4.5MiB of labels and boot
#    area ZFS keeps at the two ends, times the number of children.
child=$(( S - LOST - 5 * 1024 * 1024 ))
limit=$(( child * 3 ))
run zpool get -Hp size dptank raidz1-0
run zpool set size_limit=$limit dptank raidz1-0
run zpool get -Hp size,size_limit dptank raidz1-0

victim=${loops[1]}
# 2-3.
run zpool offline dptank $victim
run zpool sync dptank
run dd if=/dev/urandom of=/dptank/d/g bs=1M count=50 status=none
run truncate -s $((S - LOST)) $W/f1
run losetup -c $victim
run blockdev --getsize64 $victim
echo "--- labels right after the truncation"
labels $victim

# Power lost here: the pool is exported without the device having been
# opened again, and must import with only L0/L1 on it.
run zpool export dptank
run zpool import -d /dev dptank
run zpool status -P dptank

# 4-5.
run zpool online dptank $victim
run zpool wait -t resilver dptank
run zpool sync dptank
echo "--- labels after online and a sync"
labels $victim
run zpool scrub -w dptank
run zpool status -P dptank
test "$(sha256sum /dptank/d/f | cut -d' ' -f1)" = "$sum" && echo "data ok"
run zdb -mm dptank >/dev/null
