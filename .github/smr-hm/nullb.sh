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
d=/dev/nullb$(cat $n/index)
udevadm settle
echo $d
