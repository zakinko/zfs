#!/bin/sh
# Export an aclscope=directory file system whose ACLs carry AFS rights,
# for the Linux client on the runner, and take locks on the server for
# comparison.
set -eux
export PATH=/usr/local/sbin:/usr/local/bin:$PATH
out=/var/tmp/aclscope-out
mkdir -p $out
L=$PWD/tests/zfs-tests/tests/functional/acl/aclscope/aclscope_lock.py
cp $L /var/tmp/aclscope_lock.py && chmod 644 /var/tmp/aclscope_lock.py
pw groupadd nfsg -g 5000 2>/dev/null || true
for u in 1 2 3; do pw useradd nu$u -u 500$u -g 5000 -m -s /bin/sh \
    2>/dev/null || true; done
truncate -s 1G /var/tmp/nfs.img
zpool create -f -O acltype=nfsv4 -O aclinherit=passthrough nfsp \
    /var/tmp/nfs.img
zfs create -o aclscope=directory nfsp/afs
chmod 0777 /nfsp/afs
for d in /nfsp/afs/d /nfsp/afs/e; do
	mkdir $d
	chmod 0700 $d
	setfacl -b $d
	setfacl -a 0 user:nu1:rwpdaARWcs:fdi:allow $d
	setfacl -a 0 user:nu1:rwxpDaRcs:d:allow $d
	# nu2 reads with k; nu3 reads without
	setfacl -a 0 user:nu2:raRcs+kABCDEFGH:fdi:allow $d
	setfacl -a 0 user:nu2:xaRcs+-A-C-E-G-:d:allow $d
	setfacl -a 0 user:nu3:raRcs:fdi:allow $d
	setfacl -a 0 user:nu3:xaRcs:d:allow $d
	echo hello > $d/f
	chown nu1:nfsg $d/f
	chmod 0600 $d/f
done
getfacl /nfsp/afs/d | tee $out/nfs-server-d.txt
getfacl /nfsp/afs/d/f | tee $out/nfs-server-f.txt
getfacl -v /nfsp/afs/d/f | tee $out/nfs-server-f-verbose.txt
for u in nu2 nu3; do
	for how in fcntl flock; do
		su -m $u -c "python3 /var/tmp/aclscope_lock.py r $how /nfsp/afs/d/f"
		echo "server $u read lock $how rc=$?"
	done
done 2>&1 | tee $out/nfs-server-locks.txt || true
cat > /etc/exports <<EOX
V4: /nfsp -sec=sys
/nfsp/afs -maproot=root
EOX
sysrc -q nfs_server_enable=YES nfsv4_server_enable=YES nfsuserd_enable=NO \
    mountd_enable=YES rpcbind_enable=YES >/dev/null
sysctl vfs.nfsd.enable_stringtouid=1 vfs.nfs.enable_uidtostring=1
sysctl vfs.nfsd.issue_delegations=0
service rpcbind start || true
service mountd start || true
service nfsd start
sleep 2
sockstat -4l | grep 2049
