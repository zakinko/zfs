#!/bin/sh
# Build the measuring rig: a drive-managed SMR stand-in and a CMR control.
#
#  smr: null_blk zoned (sequential zones + a few conventional zones), with
#       dm-zoned on top.  dm-zoned stages random writes in the conventional
#       zones and reclaims them into sequential zones, which is what the
#       persistent cache of a DM-SMR drive does.
#  cmr: null_blk, not zoned, same size and same bandwidth cap.
#
# usage: rig.sh up | down
set -e
SIZE_MB=${SIZE_MB:-4096}
ZONE_MB=${ZONE_MB:-64}
CONV=${CONV:-8}
MBPS=${MBPS:-200}
CFG=/sys/kernel/config/nullb

mk() {	# name zoned [size_mb]
	d=$CFG/$1
	mkdir $d
	echo 4096 > $d/blocksize
	echo ${3:-$SIZE_MB} > $d/size
	echo 1 > $d/memory_backed
	echo $MBPS > $d/mbps
	if [ "$2" = 1 ]; then
		echo 1 > $d/zoned
		echo $ZONE_MB > $d/zone_size
		echo $CONV > $d/zone_nr_conv
	fi
	echo 1 > $d/power
}

case $1 in
up)
	modprobe null_blk nr_devices=0
	mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
	modprobe dm-zoned
	mk smrz 1
	mk cmr 0
	[ -n "$SRC" ] && mk src 0 $SRC
	sleep 1
	# newer kernels name the disk after the configfs directory
	for n in smrz cmr ${SRC:+src}; do
		if [ -b /dev/$n ]; then eval D_$n=$n; else eval D_$n=nullb$(cat $CFG/$n/index); fi
	done
	Z=$D_smrz C=$D_cmr
	for b in $Z $C; do
		b=/sys/block/$b
		echo "$b zoned=$(cat $b/queue/zoned) nr_zones=$(cat $b/queue/nr_zones) chunk=$(cat $b/queue/chunk_sectors)"
	done
	yes | dmzadm --format /dev/$Z
	dmzadm --start /dev/$Z
	ls -l /dev/mapper
	DMZ=$(ls /dev/mapper | grep dmz | head -1)
	echo "SMR=/dev/mapper/$DMZ" > /var/tmp/rig.env
	echo "CMR=/dev/$C" >> /var/tmp/rig.env
	echo "ZDEV=/dev/$Z" >> /var/tmp/rig.env
	[ -n "$SRC" ] && echo "SRC=/dev/$D_src" >> /var/tmp/rig.env
	cat /var/tmp/rig.env
	. /var/tmp/rig.env
	echo "smr size $(blockdev --getsize64 $SMR) cmr size $(blockdev --getsize64 $CMR)"
	;;
down)
	. /var/tmp/rig.env
	dmzadm --stop $ZDEV || true
	for d in $CFG/*; do echo 0 > $d/power; rmdir $d; done
	;;
esac
