#!/bin/bash
# measure.sh label : what does this zfs do with a host-managed device?
set -u
L=$1
cfg=/sys/kernel/config/nullb
H=$(dirname $0)
r() { echo "+ $*"; "$@"; echo "= exit $?"; }
zones() { blkzone report $1 | awk '{print}' | grep -v "CONVENTIONAL" | grep -v "wptr 0x000000 " || echo "(all sequential zones empty)"; }
off() { echo 0 > $cfg/$1/power; rmdir $cfg/$1; }

echo "##### [$L] rig: host-managed null_blk, 512MiB, 64MiB zones"
for conv in 2 0; do
	D=$($H/nullb.sh hm$conv 512 1 64 $conv) || exit 1
	echo "### [$L] nr_conv=$conv dev=$D zoned=$(cat /sys/block/${D#/dev/}/queue/zoned) max_open=$(cat /sys/block/${D#/dev/}/queue/max_open_zones) max_active=$(cat /sys/block/${D#/dev/}/queue/max_active_zones)"
	if [ $conv = 2 ]; then
		echo "## rig proof: write not at wp of zone 2 must fail, at wp must work"
		r dd if=/dev/zero of=$D bs=4k count=1 seek=$((128*256)) oflag=direct
		r dd if=/dev/zero of=$D bs=4k count=1 seek=$((128*256+1)) oflag=direct
		r dd if=/dev/zero of=$D bs=4k count=1 seek=$((128*256+3)) oflag=direct
		r dd if=/dev/zero of=$D bs=4k count=1 seek=$((128*256)) oflag=direct
		blkzone report -o $((128*2048)) -c 1 $D
		r blkzone reset $D
	fi
	dmesg -C
	r zpool create -f p$conv $D
	r zpool status -v p$conv
	if zpool list p$conv >/dev/null 2>&1; then
		r dd if=/dev/urandom of=/p$conv/f bs=1M count=64
		r zpool sync p$conv
		r zpool status -v p$conv
		r zpool export p$conv
		r zpool import -d /dev p$conv
		r zpool status -v p$conv
		zpool destroy -f p$conv 2>/dev/null
	fi
	echo "## zones written:"; zones $D
	echo "## dmesg:"; dmesg | tail -25
	echo "## dbgmsg:"; tail -15 /proc/spl/kstat/zfs/dbgmsg
	off hm$conv
done

echo "##### [$L] import path: pool made on a regular null_blk, then the same memory turned host-managed"
D=$($H/nullb.sh conv 512 0) || exit 1
r zpool create -f q $D
r dd if=/dev/urandom of=/q/f bs=1M count=16
r zpool export q
echo 0 > $cfg/conv/power
echo 1 > $cfg/conv/zoned; echo 64 > $cfg/conv/zone_size; echo 2 > $cfg/conv/zone_nr_conv
if echo 1 > $cfg/conv/power; then
	udevadm settle
	echo "zoned=$(cat /sys/block/${D#/dev/}/queue/zoned)"
	dmesg -C
	r timeout 300 zpool import -d /dev q
	r timeout 30 zpool status -v q
	r timeout 30 zpool events
	dmesg | tail -20
	ps -eo pid,stat,wchan:30,cmd | grep -E 'zpool|txg' | head
	echo "## dbgmsg:"; tail -15 /proc/spl/kstat/zfs/dbgmsg
	timeout 60 zpool export q 2>/dev/null; timeout 60 zpool destroy -f q 2>/dev/null || { echo 'q is stuck; leaving the device'; exit 0; }
else
	echo "null_blk would not change zoned on the same device"
fi
off conv
exit 0
