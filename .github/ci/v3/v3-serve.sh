#!/bin/sh
# Inside the VM: ZFS and nfsd serving NFSv3 (and its NFSACL side band) to
# clients outside, with a pair of areas per client.
#
#   v3-serve.sh DIR BUILD FLAGS LABEL...
#
# rpcbind, nfsd and mountd (port 4046) are what QEMU maps to the runner.
# Touches FLAGS/ready when the export is up, restarts nfsd on FLAGS/restart,
# waits for FLAGS/done, then
# prints every file of the areas as the server has it.
set -u
B=$1; Z=$2; FLAGS=$3; shift 3
cd $Z
. .github/ci/ownerrights-lib.sh
. .github/ci/xdacl-lib.sh
uname -r
PATH=$Z:$PATH
insmod $Z/module/spl.ko || { echo "FAIL: spl"; exit 1; }
insmod $Z/module/zfs.ko || { echo "FAIL: zfs"; exit 1; }
for i in /sys/class/net/*; do
	n=${i##*/}
	[ $n != lo ] || continue
	ip link set $n up
	ip addr add 10.0.2.15/24 dev $n
done
ip route add default via 10.0.2.2
mkdir -p $B
mount -t tmpfs tmpfs $B
T=$B/tank
truncate -s 512M $B/tank.img
zpool create -f -m $T tank $B/tank.img || { echo "FAIL: pool"; exit 1; }
zfs create -o acltype=nfsv4 -o aclmode=passthrough -o aclinherit=passthrough \
    -o xattr=sa tank/s
chmod 777 $T/s
for p in acl_mode_old acl_trivial_old acl_delete_old; do
	echo "zfs_$p=$(cat /sys/module/zfs/parameters/zfs_$p 2>/dev/null)"
done
for L; do
	for d in v3or-$L v3st-$L; do
		mkdir $T/s/$d; chown 0:3000 $T/s/$d; chmod 770 $T/s/$d
		aces="A::OWNER@:$FULL,A:fdg:3000:$GRP"
		case $d in v3or-*) aces="$aces,A:fd:OWNER_RIGHTS@:c" ;; esac
		$XS -s "$aces" $T/s/$d; echo "nfs4_setfacl --xdacl $d rc=$?"
		full $T/s/$d | sed 's/^/    /'
	done
done
members
mount -t tmpfs tmpfs /var/lib/nfs
mkdir -p /var/lib/nfs/rpc_pipefs /var/lib/nfs/v4recovery
touch /var/lib/nfs/etab /var/lib/nfs/rmtab
mount -t rpc_pipefs sunrpc /var/lib/nfs/rpc_pipefs
mount -t nfsd nfsd /proc/fs/nfsd
rpcbind -w 2>/dev/null || rpcbind
exportfs -o rw,sync,no_root_squash,insecure,no_subtree_check,fsid=1 "*:$T/s"
rpc.mountd -p 4046
echo 10 > /proc/fs/nfsd/nfsv4gracetime 2>/dev/null
rpc.nfsd 8
sleep 5
cat /proc/fs/nfsd/versions
rpcinfo -p
exportfs -v
echo "export $T/s"
echo "$T/s" > $FLAGS/export
: > $FLAGS/ready
# FLAGS/restart: stop nfsd and start it again (v3excl.py), as the server
# that forgets what it was told on a restart.
i=0
while [ ! -e $FLAGS/done ] && [ $i -lt 3600 ]; do
	if [ -e $FLAGS/restart ]; then
		rm -f $FLAGS/restart
		rpc.nfsd 0; sleep 1; rpc.nfsd 8; sleep 3
		echo "nfsd restarted: $(cat /proc/fs/nfsd/threads)"
		: > $FLAGS/restarted
	fi
	sleep 1; i=$((i + 1))
done
echo "waited ${i}s"
echo "##### as the server has it"
sh .github/ci/v3/sdump.sh $T/s "$XG"
echo "PASS: served"
