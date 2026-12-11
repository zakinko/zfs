#!/bin/bash
# repro.sh label: create on a host-managed null_blk, then import a pool
# whose device has turned host-managed.  Where import does not return,
# show where it waits.
set -u
L=$1
cfg=/sys/kernel/config/nullb
H=$(dirname $0)
r() { echo "+ $*"; "$@"; echo "= exit $?"; }
cat /sys/module/zfs/version
uname -r

echo "##### [$L] zpool create on a host-managed device (2 conventional zones)"
D=$($H/nullb.sh hm 512 1 64 2) || exit 1
echo "zoned=$(cat /sys/block/${D#/dev/}/queue/zoned)"
r zpool create -f p $D
blkzone report $D | grep -v CONVENTIONAL | grep -v 'wptr 0x000000 ' || echo "(all sequential zones empty)"
zpool destroy -f p 2>/dev/null
echo 0 > $cfg/hm/power; rmdir $cfg/hm

echo "##### [$L] zpool import after the device turned host-managed"
D=$($H/nullb.sh conv 512 0) || exit 1
r zpool create -f q $D
r dd if=/dev/urandom of=/q/f bs=1M count=16
r zpool export q
echo 0 > $cfg/conv/power
echo 1 > $cfg/conv/zoned; echo 64 > $cfg/conv/zone_size; echo 2 > $cfg/conv/zone_nr_conv
echo 1 > $cfg/conv/power
udevadm settle
echo "zoned=$(cat /sys/block/${D#/dev/}/queue/zoned)"
dmesg -C
# bg label cmd...: run it, and if it has not returned in 120 seconds,
# show where it waits and go on.
bg() {
	echo "+ $*"
	"$@" > bg.out 2>&1 &
	local p=$!
	for i in $(seq 1 24); do kill -0 $p 2>/dev/null || break; sleep 5; done
	if kill -0 $p 2>/dev/null; then
		echo "## '$*' has not returned after 120 seconds"
		cat bg.out
		ps -o pid,stat,wchan:32,cmd -p $p
		echo "## /proc/$p/stack"; cat /proc/$p/stack
		echo "## blocked tasks"; dmesg -C; echo w > /proc/sysrq-trigger; sleep 2
		dmesg | head -200
		STUCK=1
		return 0
	fi
	wait $p; echo "= exit $?"; cat bg.out
}
STUCK=0
bg zpool import -d /dev q
[ $STUCK = 0 ] && bg zpool status -v q
[ $STUCK = 0 ] && bg dd if=/dev/urandom of=/q/g bs=1M count=16
[ $STUCK = 0 ] && bg zpool sync q
[ $STUCK = 0 ] && bg zpool status -v q
[ $STUCK = 0 ] && bg zpool export q
[ $STUCK = 0 ] && bg zpool get -H -o value failmode q
echo "## dmesg"; dmesg | grep -v -i sysrq | head -60
echo "## dbgmsg"; tail -40 /proc/spl/kstat/zfs/dbgmsg
exit 0
