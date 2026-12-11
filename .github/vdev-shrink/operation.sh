#!/bin/bash
#
# Run the steps written in OPERATION.md on fake disks of different sizes,
# and print each command with its output.  Sizes are 1/10000 of the real
# ones: 3600M stands for a 36TB disk, 3000M for a 30TB one.
#
set -u
W=/var/tmp/vdev-shrink-op
mkdir -p $W
run() { echo "# $*"; "$@" 2>&1; echo "[rc=$?]"; }
section() { echo; echo "=== $*"; }

loops=()
mkloop() { # size name
	truncate -s $1 $W/$2
	local l=$(losetup -f --show $W/$2)
	loops+=($l)
	echo "$2 -> $l ($1)" >&2
	echo $l
}
cleanup() {
	zpool destroy -f optank 2>/dev/null
	zpool destroy -f wdtank 2>/dev/null
	zpool destroy -f wdtank2 2>/dev/null
	zpool destroy -f sltank 2>/dev/null
	for l in "${loops[@]}"; do losetup -d $l 2>/dev/null; done
	modprobe -r scsi_debug 2>/dev/null
	rm -rf $W
}
trap cleanup EXIT

# Partition one disk: a single ZFS partition of PART_MB MiB from 1 MiB.
PART_MB=2990
part() { # dev label
	sgdisk -Z $1 >/dev/null 2>&1
	run sgdisk -a 2048 -n 1:1M:+${PART_MB}M -t 1:BF01 -c 1:$2 $1
	partprobe $1 2>/dev/null; udevadm settle
}

section "1. GPT partitions of the guaranteed size"
d1=$(mkloop 3600M d1); d2=$(mkloop 3600M d2); d3=$(mkloop 3600M d3)
d4=$(mkloop 3600M d4); n1=$(mkloop 3000M n1); n2=$(mkloop 3010M n2)
for d in d1 d2 d3 d4 n1 n2; do part ${!d} op-$d; done
run lsblk -b -o NAME,SIZE ${loops[@]}
run zpool create -f -o ashift=12 -o autoexpand=off optank raidz2 \
    ${d1}p1 ${d2}p1 ${d3}p1 ${d4}p1
run zfs create -o compression=off optank/data
run dd if=/dev/urandom of=/optank/data/f bs=1M count=500 status=none
sum=$(sha256sum /optank/data/f | cut -d' ' -f1)
run zpool list -v -p optank
section "1a. replace a 3600M disk with a 3000M disk, same partition size"
run zpool replace -w optank ${d1}p1 ${n1}p1
run zpool replace -w optank ${d2}p1 ${n2}p1
run zpool status optank
run zpool scrub -w optank
test "$(sha256sum /optank/data/f | cut -d' ' -f1)" = "$sum" && echo "data ok"
section "1b. a partition 1MiB too large for the 3000M disk"
n3=$(mkloop 3000M n3)
PART_MB=3000 part $n3 too-big

section "2. whole-disk vdevs (zpool partitions the disk itself)"
w1=$(mkloop 3600M w1); w2=$(mkloop 3600M w2); w3=$(mkloop 3000M w3)
run zpool create -f -o ashift=12 wdtank mirror $w1 $w2
run lsblk -b -o NAME,SIZE,PARTLABEL $w1
run zpool list -v -p wdtank
run zpool replace wdtank $w1 $w3
run zpool get -H -o value autoexpand wdtank

section "1c. a SCSI disk from scsi_debug"
if modprobe scsi_debug dev_size_mb=3000 sector_size=4096 2>/dev/null; then
	udevadm settle; sleep 2
	sd=$(lsscsi 2>/dev/null | awk '/scsi_debug/ {print $NF}' | head -1)
	[ -z "$sd" ] && sd=/dev/$(ls /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block | head -1)
	run sg_readcap -l $sd
	PART_MB=2990 part $sd op-sd
	victim=${d3}p1
	run zpool replace -w optank $victim ${sd}1
	run zpool status -P optank
else
	echo "scsi_debug not available"
fi

section "3. grow the partitions later, once every disk is larger"
# Put the 3600M disks back in place of the small ones, then recreate
# each partition at the same start with a larger end, and online -e.
if [ -n "${sd:-}" ]; then
	run zpool labelclear -f ${victim}
	run zpool replace -w optank ${sd}1 ${victim}
fi
for pair in "n1:d1" "n2:d2"; do
	o=${pair%:*}; n=${pair#*:}
	run zpool labelclear -f ${!n}p1
	run zpool replace -w optank ${!o}p1 ${!n}p1
done
for d in d1 d2 d3 d4; do
	dev=${!d}
	run sgdisk -d 1 -n 1:1M:0 -t 1:BF01 -c 1:op-$d $dev
	run partprobe $dev
	udevadm settle
	run blockdev --getsize64 ${dev}p1
done
run zpool list -v -p optank
for d in d1 d2 d3 d4; do run zpool online -e optank ${!d}p1; done
run zpool list -v -p optank

section "2b. whole disk on a SCSI disk: zpool makes partitions 1 and 9"
if [ -n "${sd:-}" ]; then
	run zpool labelclear -f ${sd}1
	sgdisk -Z $sd >/dev/null 2>&1; partprobe $sd; udevadm settle
	run zpool create -f -o ashift=12 wdtank2 $sd
	udevadm settle
	run lsblk -b -o NAME,SIZE,PARTLABEL $sd
	run sgdisk -p $sd
	run zpool list -v -p wdtank2
	run zpool destroy wdtank2
fi

section "5. size_limit (only on the branch)"
if zpool get -H size_limit optank raidz2-0 >/dev/null 2>&1; then
	s1=$(mkloop 3600M s1); s2=$(mkloop 3600M s2); s3=$(mkloop 3000M s3)
	run zpool create -f -o ashift=12 sltank mirror $s1 $s2
	run zpool replace sltank $s1 $s3
	run zpool get -Hp size sltank mirror-0
	# Ask for the size of the smaller disk's ZFS partition, less the
	# labels at both ends.
	small=$(( $(blockdev --getsize64 $s3) - 10 * 1024 * 1024 ))
	run zpool set size_limit=$small sltank mirror-0
	run zpool get -Hp size,size_limit sltank mirror-0
	run zpool replace -w sltank $s1 $s3
	run zpool status sltank
else
	echo "this zpool has no size_limit property"
fi
