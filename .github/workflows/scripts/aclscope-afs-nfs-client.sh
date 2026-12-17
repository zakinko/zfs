#!/bin/bash
# From the Linux runner, look at the AFS rights of the VM's export:
# whether the ACL attribute carries any, whether a SETATTR with one is
# refused, what a SETATTR without them leaves on the server, and whether
# k counts for a lock taken over NFSv4.
set -ux
out=/tmp/aclscope-client
mkdir -p $out
exec > >(tee $out/nfs-client.txt) 2>&1
A=$PWD/tests/zfs-tests/tests/functional/acl/aclscope
cp $A/aclscope_lock.py $A/aclscope_nfs4acl.py /tmp/ && chmod 644 /tmp/*.py
sudo apt-get -qq install -y nfs-common nfs4-acl-tools >/dev/null
sudo groupadd -g 5000 nfsg || true
for u in 1 2 3; do sudo useradd -u 500$u -g 5000 -m nu$u || true; done
sudo modprobe nfsv4
echo Y | sudo tee /sys/module/nfs/parameters/nfs4_disable_idmapping
sudo mkdir -p /mnt/afs
sudo mount -t nfs4 -o vers=4.2,port=2049,proto=tcp 127.0.0.1:/afs /mnt/afs
vm() { ssh freebsd "$@"; }
AFS=0x3c00f800

echo "== the ACL attribute as the client gets it"
seen=0
for p in /mnt/afs/d /mnt/afs/d/f; do
	sudo nfs4_getfacl $p
	for m in $(sudo python3 /tmp/aclscope_nfs4acl.py mask $p); do
		echo "$p mask $m"
		(( m & AFS )) && seen=1
	done
done
[ $seen = 0 ] && echo "PASS: no AFS right reached the client" ||
    echo "FAIL: an AFS right reached the client"

echo "== a SETATTR with an AFS right"
sudo python3 /tmp/aclscope_nfs4acl.py add /mnt/afs/e 5003 r+k fdi
echo "setattr with k rc=$?"
vm "getfacl /nfsp/afs/e" | grep nu3
echo "== a SETATTR without, on a directory whose ACL has some"
sudo python3 /tmp/aclscope_nfs4acl.py add /mnt/afs/e 5003 r fdi
echo "setattr without rc=$?"
vm "getfacl /nfsp/afs/e"

echo "== locks over NFSv4: nu2 has k, nu3 not"
for u in 5002 5003; do
	for how in fcntl flock; do
		sudo setpriv --reuid $u --regid 5000 --clear-groups \
		    python3 /tmp/aclscope_lock.py r $how /mnt/afs/d/f
		echo "client uid $u read lock $how rc=$?"
	done
done
sudo umount /mnt/afs
