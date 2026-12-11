#!/bin/sh
# Compare aclscope=file and aclscope=directory on Linux for stat, open
# and create as an unprivileged user, with a small and a large
# directory ACL, cold (just after import) and warm (the same pass again
# R times).  directory-nocache sets zfs_aclscope_cache=0.
# usage: aclscope-linux-bench.sh <outdir>
set -eu
out=$1
mkdir -p $out
P=/sys/module/zfs/parameters
cc -O2 -Wall -Wextra -o /usr/local/bin/aclscope-bench \
    .github/workflows/scripts/aclscope-bench.c
id benchu >/dev/null 2>&1 || useradd -u 5101 -M -N -g 100 benchu
mkdir -p /var/tmp/aclbench
img=/var/tmp/aclbench/img
truncate -s 4G $img
zpool create -f -O acltype=nfsv4 -O aclinherit=passthrough \
    -O atime=off -m /bench bench $img
N=2000
R=20
res=$out/bench.txt
echo "scope aces mode pass ns_per_op" > $res
for aces in 4 64; do
	for scope in file directory directory-nocache; do
		cache=1
		[ $scope = directory-nocache ] && cache=0
		echo $cache > $P/zfs_aclscope_cache
		zfs create -o aclscope=${scope%%-*} bench/$scope-$aces
		d=/bench/$scope-$aces/d
		mkdir $d
		chmod 0700 $d
		nfs4_setfacl -s A::OWNER@:rwaDdxtTnNcCoy $d
		k=0
		# padding entries for users that are not the caller
		while [ $k -lt $((aces - 2)) ]; do
			nfs4_setfacl -a A:fdi:$((6000 + k)):r $d
			k=$((k + 1))
		done
		nfs4_setfacl -a A:fdi:5101:rwadtTnNcy $d
		nfs4_setfacl -a A:d:5101:rwxaDtncy $d
		i=0
		while [ $i -lt $N ]; do
			: > $d/f$i
			i=$((i + 1))
		done
		chown 5101 $d/f*
		for mode in stat open create; do
			zpool export bench
			zpool import -d /var/tmp/aclbench bench
			for pass in cold warm; do
				r=$R
				[ $pass = cold ] && r=1
				ns=$(setpriv --reuid 5101 --regid 100 --clear-groups \
				    /usr/local/bin/aclscope-bench $d $N $r $mode)
				echo "$scope $aces $mode $pass $ns" | tee -a $res
			done
		done
	done
done
nfs4_getfacl /bench/directory-64/d | head -5 > $out/bench-acl.txt
nfs4_getfacl /bench/directory-64/d/f0 | head -5 >> $out/bench-acl.txt
echo 1 > $P/zfs_aclscope_cache
zpool destroy bench
rm -rf /var/tmp/aclbench
