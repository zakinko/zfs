#!/bin/bash
# Step by step, with a deadline on each step, so a hang shows where.
H=$(dirname $0)
echo 1 > /sys/module/zfs/parameters/zfs_zoned_enabled
echo 1 > /sys/module/zfs/parameters/zfs_dbgmsg_enable
step() {
	echo "+ $*"
	timeout 120 "$@"; rc=$?
	echo "= $rc"
	if [ $rc = 124 ]; then
		$H/hang.sh
		exit 1
	fi
}
a=$($H/nullb.sh zfszda 1024 1 64 4)
b=$($H/nullb.sh zfszdb 1024 1 64 4)
step zpool create -f sp $a
step zpool status sp
step dd if=/dev/urandom of=/sp/f bs=1M count=200
step zpool sync sp
step zpool status -v sp
blkzone report $a | head -12
step zpool export sp
step zpool import -d /dev sp
step zpool scrub -w sp
step zpool status -v sp
step zpool destroy sp
blkzone reset $a
step zpool create -f sp mirror $a $b
step dd if=/dev/urandom of=/sp/f bs=1M count=200
step zpool sync sp
step zpool status -v sp
step zpool destroy sp
grep zoned /proc/spl/kstat/zfs/dbgmsg | tail -20
