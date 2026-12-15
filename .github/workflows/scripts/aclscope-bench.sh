#!/bin/sh
# Compare aclscope=file and aclscope=directory for stat, open and
# create as an unprivileged user, with a small and a large directory
# ACL, cold (just after import) and warm (the same pass again).
set -eu
# The base system has its own zfs(8); use the one just built
export PATH=/usr/local/sbin:/usr/local/bin:$PATH
out=/var/tmp/aclscope-out
mkdir -p $out
cc -O2 -Wall -Wextra -o /usr/local/bin/aclscope-bench \
    .github/workflows/scripts/aclscope-bench.c
pw useradd benchu -u 5101 -m -s /bin/sh 2>/dev/null || true
truncate -s 4G /var/tmp/bench.img
zpool create -f -O acltype=nfsv4 -O aclinherit=passthrough \
    -O atime=off bench /var/tmp/bench.img
N=2000
R=20
res=$out/bench.txt
echo "scope aces mode pass ns_per_op" > $res
for aces in 4 64; do
	# directory: the change attribute takes the generation the access
	# check read; -lookup looks the directory up again (as v4); -none
	# leaves it out; -nocache also builds the ACL on every check.
	for scope in file directory directory-lookup directory-none \
	    directory-nocache; do
		cache=1
		filerev=0
		case $scope in
		directory-lookup) filerev=1 ;;
		directory-none) filerev=2 ;;
		directory-nocache) cache=0 ;;
		esac
		sysctl vfs.zfs.aclscope_cache=$cache
		sysctl vfs.zfs.aclscope_filerev=$filerev
		zfs create -o aclscope=${scope%%-*} bench/$scope-$aces
		d=/bench/$scope-$aces/d
		mkdir $d
		chmod 0700 $d
		setfacl -b $d
		k=0
		# padding entries for users that are not the caller
		while [ $k -lt $((aces - 2)) ]; do
			setfacl -a 0 user:$((6000 + k)):r:fdi:allow $d
			k=$((k + 1))
		done
		setfacl -a 0 user:benchu:rwpdaARWcs:fdi:allow $d
		setfacl -a 0 user:benchu:rwxpDaRcs:d:allow $d
		i=0
		while [ $i -lt $N ]; do
			: > $d/f$i
			i=$((i + 1))
		done
		chown benchu $d/f* 2>/dev/null || true
		for mode in stat open create; do
			zpool export bench
			zpool import -d /var/tmp bench
			for pass in cold warm; do
				r=$R
				[ $pass = cold ] && r=1
				ns=$(su -m benchu -c "/usr/local/bin/aclscope-bench \
				    $d $N $r $mode")
				echo "$scope $aces $mode $pass $ns" | tee -a $res
			done
		done
	done
done
getfacl /bench/directory-64/d | head -5 >> $out/bench-acl.txt
getfacl /bench/directory-64/d/f0 | head -5 >> $out/bench-acl.txt
sysctl vfs.zfs.aclscope_cache=1
sysctl vfs.zfs.aclscope_filerev=0
zpool destroy bench
rm -f /var/tmp/bench.img
