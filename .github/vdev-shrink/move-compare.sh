#!/bin/bash
#
# Shrink a used mirror and a used raidz1 (blocks of a file system and of
# its snapshot in the last metaslabs) with whatever this module offers,
# and print the numbers: metaslabs before and after, bytes allocated past
# the limit, and whether a smaller device can then replace a child.
# Run with the module of vdev-shrink-v2 (size_limit, no moving) and of
# vdev-shrink-v3 (devsize_limit, moving) to compare.
#
set -u
W=/var/tmp/vdev-shrink-cmp
mkdir -p $W
G=$((2 * 1024 * 1024 * 1024))
run() { echo "# $*"; "$@" 2>&1; echo "[rc=$?]"; }
cleanup() { zpool destroy -f cmp 2>/dev/null; rm -rf $W; }
trap cleanup EXIT

mss() { zdb -mP cmp | awk '$1 == "metaslab" && $2 == 1 {print $4; exit}'; }
count() { zdb -mP cmp | awk '$1=="vdev" && s {exit} $1=="vdev" {s=1}
    $1=="metaslab" && $3=="offset" {n++} END {print n+0}'; }
past() { zdb -mP cmp | awk -v f=$1 -v m=$2 '$1=="vdev" && s {exit}
    $1=="vdev" {s=1} $1=="metaslab" && $3=="offset" && $2>=f {t+=m-$8}
    END {print t+0}'; }

one() { # type nchildren data_children scratch_mb mb_each
	local type=$1 n=$2 dc=$3 scratch=$4 mb=$5 devs=() small=()
	echo; echo "=== $type, $n children"
	for ((i = 0; i < n; i++)); do
		truncate -s $G $W/d$i; devs+=($W/d$i)
		truncate -s $((G * 3 / 4)) $W/s$i; small+=($W/s$i)
	done
	zpool create -f cmp $type "${devs[@]}"
	zfs create -o compression=off cmp/scratch
	dd if=/dev/urandom of=/cmp/scratch/s bs=1M count=$scratch status=none
	zfs create -o compression=off cmp/fs
	for i in 0 1 2 3; do
		dd if=/dev/urandom of=/cmp/fs/f$i bs=1M count=$mb status=none
	done
	zfs snapshot cmp/fs@snap
	rm /cmp/fs/f0 /cmp/fs/f1
	dd if=/dev/urandom of=/cmp/fs/g bs=1M count=$mb status=none
	zfs destroy cmp/scratch; zpool sync cmp; sleep 5; zpool sync cmp
	local m=$((16#$(mss))) c=$(count)
	local keep=$(((G * dc * 5 / 8) / m))
	local limit=$((keep * m))
	echo "metaslab size $m, metaslabs $c, keep $keep"
	echo "allocated past metaslab $keep before: $(past $keep $m)"
	local vdev=$(zpool list -Hv cmp | awk 'NR==2 {print $1}')
	if zpool get -H devsize_limit cmp $vdev >/dev/null 2>&1; then
		local child=$(( (limit + dc - 1) / dc ))
		child=$(( (child + 262143) / 262144 * 262144 + 4718592 ))
		run zpool set devsize_limit=$child cmp $vdev
	else
		run zpool set size_limit=$limit cmp $vdev
	fi
	zpool wait -t remove cmp 2>/dev/null; zpool sync cmp; zpool sync cmp
	echo "metaslabs after: $(count) (before $c)"
	echo "allocated past metaslab $keep after: $(past $keep $m)"
	run zpool get -Hp size cmp $vdev
	run zpool get -H feature@vdev_shrink cmp
	run zpool replace -w cmp ${devs[0]} ${small[0]}
	run zpool scrub -w cmp
	zpool status cmp | grep -E "errors:|remove:"
	zpool destroy cmp
	rm -f $W/*
}

one mirror 2 1 900 150
one raidz1 3 3 1800 300
