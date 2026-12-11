#!/bin/sh
# Mount the VM's aclscope=directory export from the Linux runner and
# count where the client disagrees with the server: how long a changed
# directory ACL takes to reach an access(2) and an open(2) on a file
# already in it, what the ACL and mode look like from the client, and
# what chmod and setfacl on a file do.
set -ux
out=/tmp/aclscope-client
mkdir -p $out
log=$out/nfs-client.txt
exec > >(tee $log) 2>&1
sudo apt-get -qq install -y nfs-common nfs4-acl-tools >/dev/null
sudo groupadd -g 5000 nfsg || true
sudo useradd -u 5001 -g 5000 -m nu1 || true
sudo useradd -u 5002 -g 5000 -m nu2 || true
sudo modprobe nfsv4
echo Y | sudo tee /sys/module/nfs/parameters/nfs4_disable_idmapping
uname -r
sudo mkdir -p /mnt/afs
sudo mount -t nfs4 -o vers=4.2,port=2049,proto=tcp 127.0.0.1:/afs /mnt/afs
mount | grep /mnt/afs
grep -o 'ac[a-z]*=[0-9]*' /proc/mounts | sort -u
f=/mnt/afs/d/f
vm() { ssh freebsd "$@"; }

echo "== ACL and mode as the client sees them"
sudo ls -ln $f
sudo nfs4_getfacl $f
sudo -u nu1 nfs4_getfacl $f
sudo nfs4_getfacl /mnt/afs/d

echo "== chmod and setfacl on a file from the client"
sudo -u nu1 chmod 000 $f; echo "nu1 chmod 000 rc=$?"
sudo ls -ln $f
sudo -u nu1 cat $f; echo "nu1 cat after chmod 000 rc=$?"
sudo -u nu1 nfs4_setfacl -a A::5002:r $f; echo "nu1 nfs4_setfacl rc=$?"
sudo nfs4_setfacl -a A::5002:r $f; echo "root nfs4_setfacl rc=$?"
sudo -u nu1 chmod 0644 $f

# Time from a server-side ACL change until the client gives the new
# answer, for access(2) (the client's ACCESS cache) and open(2).  One
# long-lived shell as nu2 does the checks: Linux does not trust an
# ACCESS cache entry older than the caller's login, so a new sudo for
# every check would never see the cache at all.
flipdir=$RUNNER_TEMP/aclscope-flip
mkdir -p $flipdir
chmod 1777 $flipdir
# watch <test|cat> <want rc> <server command>; prints seconds, or
# never if the answer did not change within 180 seconds
watch() {
	rm -f $flipdir/t
	sudo -u nu2 bash -c '
		f=$1; how=$2; want=$3; out=$4
		if [ $how = test ]; then test -r $f; else cat $f >/dev/null 2>&1; fi
		echo "primed rc=$?" >&2
		end=$((SECONDS + 180))
		while [ $SECONDS -lt $end ]; do
			if [ $how = test ]; then test -r $f; else cat $f >/dev/null 2>&1; fi
			[ $? -eq $want ] && { date +%s.%N > $out; exit 0; }
			sleep 0.05
		done' _ $f $1 $2 $flipdir/t &
	pid=$!
	sleep 2
	vm "$3"
	t0=$(date +%s.%N)
	wait $pid
	if [ -s $flipdir/t ]; then
		echo "$(cat $flipdir/t) - $t0" | bc
	else
		echo never
	fi
}

for how in test cat; do
	echo "== grant nu2 read, measured with $how"
	echo "grant $how seconds: $(watch $how 0 \
	    'setfacl -a 0 user:nu2:r:fdi:allow /nfsp/afs/d')"
	echo "== revoke nu2 read, measured with $how"
	echo "revoke $how seconds: $(watch $how 1 'setfacl -x 0 /nfsp/afs/d')"
done

# Does the delay follow the client's attribute cache?  Remount with
# other settings and time access(2) again.
for opts in actimeo=10 actimeo=30 noac ""; do
	sudo umount /mnt/afs
	sudo mount -t nfs4 -o vers=4.2,port=2049,proto=tcp${opts:+,$opts} \
	    127.0.0.1:/afs /mnt/afs
	grep ' /mnt/afs ' /proc/mounts
	echo "== [${opts:-default}] grant: $(watch test 0 \
	    'setfacl -a 0 user:nu2:r:fdi:allow /nfsp/afs/d')"
	echo "== [${opts:-default}] revoke: $(watch test 1 \
	    'setfacl -x 0 /nfsp/afs/d')"
done
grep -o 'ac[a-z]*=[0-9]*' /proc/mounts | sort -u
cat /sys/module/nfs/parameters/nfs_access_max_cachesize 2>/dev/null || true

echo "== rename across directories from the client"
vm "mkdir /nfsp/afs/e && chmod 0700 /nfsp/afs/e && setfacl -b /nfsp/afs/e && \
    setfacl -a 0 user:nu2:raRcs:fdi:allow /nfsp/afs/e && \
    setfacl -a 0 user:nu2:xaRcs:d:allow /nfsp/afs/e && \
    setfacl -a 0 user:nu1:wpxaRcs:d:allow /nfsp/afs/e"
sudo -u nu2 test -r $f; echo "nu2 test -r on d/f before rename: $?"
sudo -u nu1 mv $f /mnt/afs/e/f; echo "nu1 mv rc=$?"
sudo -u nu2 cat /mnt/afs/e/f >/dev/null; echo "nu2 cat e/f right after: $?"
echo "== hard link across directories from the client"
sudo -u nu1 sh -c ": > /mnt/afs/d/g"
sudo ln /mnt/afs/d/g /mnt/afs/e/g; echo "cross-dir ln rc=$?"
sudo ln /mnt/afs/d/g /mnt/afs/d/g2; echo "same-dir ln rc=$?"
sudo umount /mnt/afs
