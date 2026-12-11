#!/bin/bash
# nullb.sh name size_mb zoned zone_mb nr_conv -> prints /dev/nullbN
set -e
n=/sys/kernel/config/nullb/$1
mkdir $n
echo 1 > $n/memory_backed
echo $2 > $n/size
echo $3 > $n/zoned
if [ "$3" = 1 ]; then echo $4 > $n/zone_size; echo $5 > $n/zone_nr_conv; fi
echo 1 > $n/power
udevadm settle
# Newer null_blk names the disk after the configfs item.
if [ -e /sys/block/$1 ]; then d=/dev/$1; else d=/dev/nullb$(cat $n/index); fi
[ -b $d ] || { echo "no block device for $1" >&2; exit 1; }
echo $d
