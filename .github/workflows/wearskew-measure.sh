#!/bin/bash
# sectors written per child, on loop devices over tmpfs files
set -e
D=/mnt/wm; mkdir -p $D; mount -t tmpfs -o size=6g tmpfs $D
wr() { awk '{print $7}' /sys/block/${1#/dev/}/stat; }
dis() { awk '{print $14}' /sys/block/${1#/dev/}/stat; }
run() { # layout width recsize
	local lay=$1 w=$2 rs=$3 l=() a=() t=() i
	for ((i = 0; i < w; i++)); do
		truncate -s 1g $D/f$i; l+=($(losetup -f --show $D/f$i))
	done
	zpool create -f -o ashift=12 -o autotrim=on -O compression=off \
	    -O atime=off -O recordsize=$rs -O mountpoint=/wmp wm $lay ${l[@]}
	zpool sync wm
	for i in ${l[@]}; do a+=($(wr $i)); t+=($(dis $i)); done
	for i in 1 2 3; do
		dd if=/dev/urandom of=/wmp/f$i bs=1M count=100 status=none
		zpool sync wm
	done
	rm /wmp/f2; zpool sync wm; dd if=/dev/urandom of=/wmp/f4 bs=1M count=100 status=none
	zpool sync wm; zpool export wm
	local o=() p=()
	for ((i = 0; i < w; i++)); do
		o+=($((($(wr ${l[$i]}) - a[i]) / 2048))); p+=($((($(dis ${l[$i]}) - t[i]) / 2048)))
	done
	echo "MEASURE $lay w=$w rec=$rs writtenMiB=[${o[*]}] trimMiB=[${p[*]}]" \
	    "$(printf '%s\n' ${o[@]} | awk '{s+=$1;if(NR==1||$1<m)m=$1;if($1>x)x=$1}END{printf "spread=%.1f%%",100*(x-m)/(s/NR)}')"
	losetup -d ${l[@]}; rm -f $D/f*
}
for rs in 8k 16k 128k; do
	run mirror 2 $rs
	for w in 3 4 5 6; do run raidz1 $w $rs; done
	for w in 6 8; do run raidz2 $w $rs; done
	run draid1:2d:6c:1s 6 $rs
done
umount $D
