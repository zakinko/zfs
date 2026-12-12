#!/bin/bash
# Run inside the VM (vng): export an aclscope=directory file system from
# Linux nfsd and mount it back through the kernel's own client, then
# count where the client disagrees with the server.
# usage: aclscope-linux-nfs.sh <zfs tree> <outdir> [deleg]
# With deleg, only the delegation recall is measured.
# Users nu1 (5001), nu2 (5002) and nu3 (5003), group 5000, are made on
# the host before the VM starts.
set -u
Z=$1
out=$2
mode=${3:-all}
mkdir -p $out
exec > >(tee $out/nfs-$mode.txt) 2>&1
PATH=$Z:$PATH
uname -r
insmod $Z/module/spl.ko || { echo "FAIL: spl"; exit 1; }
insmod $Z/module/zfs.ko || { echo "FAIL: zfs"; exit 1; }

B=/run/za
mkdir -p $B
mount -t tmpfs tmpfs $B
truncate -s 1G $B/img
zpool create -f -O acltype=nfsv4 -O aclinherit=passthrough -O xattr=sa \
    -m $B/tank tank $B/img || { echo "FAIL: pool"; exit 1; }
zfs create -o aclscope=directory tank/afs
chmod 0777 $B/tank/afs
S=$B/tank/afs		# the server's own path
d=$S/d
mkdir $d
chmod 0700 $d
nfs4_setfacl -s A::OWNER@:rwaDdxtTnNcCoy $d
# nu1 and nu3 read and write, nu2 only looks up; file rights fdi,
# directory rights d (DESIGN.md 3, the AFS rights as NFSv4 entries)
for u in 5001 5003; do
	nfs4_setfacl -a A:fdi:$u:rwadtTnNcy $d
	nfs4_setfacl -a A:d:$u:rwxaDtncy $d
done
nfs4_setfacl -a A:fdi:5002:tncy $d
nfs4_setfacl -a A:d:5002:xtncy $d
echo hello > $d/f
chown 5001:5000 $d/f
echo "== server: the directory and the file"
nfs4_getfacl $d
nfs4_getfacl $d/f
ls -ln $d

echo 0 > /proc/sys/fs/leases-enable
mount -t tmpfs tmpfs /var/lib/nfs
mkdir -p /var/lib/nfs/rpc_pipefs /var/lib/nfs/v4recovery
touch /var/lib/nfs/etab /var/lib/nfs/rmtab
mount -t rpc_pipefs sunrpc /var/lib/nfs/rpc_pipefs
mount -t nfsd nfsd /proc/fs/nfsd
for p in /sys/module/nfsd/parameters/nfs4_disable_idmapping \
    /sys/module/nfs/parameters/nfs4_disable_idmapping; do
	[ -e $p ] && echo Y > $p
done
rpcbind -w 2>/dev/null || true
opts=rw,sync,no_root_squash,no_subtree_check,insecure	# pynfs comes from a high port
exportfs -o $opts,fsid=0,crossmnt 127.0.0.1:$B/tank
exportfs -o $opts,fsid=1 127.0.0.1:$S
rpc.mountd
rpc.nfsd 4
M=/run/mnt-afs		# the VM root is read-only; /run is tmpfs
mkdir -p $M
mnt() {
	umount $M 2>/dev/null
	mount -t nfs -o vers=4.2,nolock${1:+,$1} 127.0.0.1:/afs $M ||
	    { echo "FAIL: mount $1"; exit 1; }
	grep " $M " /proc/mounts
}
mnt ""
f=$M/d/f
as() { u=$1; shift; setpriv --reuid $u --regid 5000 --clear-groups "$@"; }
ck() { w=$1; what=$2; shift 2; "$@"; rc=$?
	if { [ $w = ok ] && [ $rc = 0 ]; } || { [ $w = no ] && [ $rc != 0 ]; }
	then echo "PASS: $what (rc=$rc)"; else echo "FAIL: $what (rc=$rc)"; fi; }

# A client holding a read delegation opens and reads from its cache
# without asking the server, so only a recall makes it see an ACL
# change.  nfsd hands out delegations only with leases enabled.
echo "== delegation"
echo 1 > /proc/sys/fs/leases-enable
mnt ""
nfs4_setfacl -a A:fdi:5002:r $d
as 5002 cat $f > /dev/null
echo "delegations held: $(cat /proc/fs/nfsd/clients/*/states 2>/dev/null |
    grep -c 'type: deleg')"
mkdir -p /run/dl; chmod 1777 /run/dl
as 5002 bash -c 'f=$1; t=$2; rm -f $t; end=$((SECONDS + 150))
	while [ $SECONDS -lt $end ]; do
		cat $f > /dev/null 2>&1 || { date +%s.%N > $t; exit 0; }
		sleep 0.05
	done' _ $f /run/dl/t &
pid=$!
sleep 2
nfs4_setfacl -x A:fdi:5002:r $d
t0=$(date +%s.%N)
wait $pid
if [ -s /run/dl/t ]; then
	echo "== [delegation] revoke cat seconds: $(echo "$(cat /run/dl/t) - $t0" | bc)"
	echo "PASS: delegation recalled on revoke"
else
	echo "== [delegation] revoke cat seconds: never"
	echo "FAIL: delegation kept reading after revoke"
fi
echo 0 > /proc/sys/fs/leases-enable
mnt ""
[ $mode = deleg ] && { umount $M; echo "PASS: nfs done"; exit 0; }

echo "== ACL and mode as the client sees them"
ls -ln $f
nfs4_getfacl $f
as 5001 nfs4_getfacl $f
nfs4_getfacl $M/d

echo "== chmod from the client: it succeeds and the ACL stays"
before=$(nfs4_getfacl $d; nfs4_getfacl $d/f)
ck ok "owner nu1 chmod 000" as 5001 chmod 000 $f
echo "mode on the server: $(stat -c %a $d/f)"
ck ok "owner nu1 still reads after chmod 000" as 5001 cat $f
ck ok "nu3, not the owner, chmod 644 with write_attributes" as 5003 chmod 644 $f
echo "mode on the server: $(stat -c %a $d/f)"
ck no "nu2, without write_attributes, chmod 600" as 5002 chmod 600 $f
ck no "owner nu1 chmod 4755 (set-id needs privilege)" as 5001 chmod 4755 $f
echo "mode on the server: $(stat -c %a $d/f)"
after=$(nfs4_getfacl $d; nfs4_getfacl $d/f)
if [ "$before" = "$after" ]; then
	echo "PASS: no ACL changed through the chmods"
else
	echo "FAIL: an ACL changed"; echo "$before"; echo "$after"
fi
ck no "nu2 cannot read after root chmod 777" sh -c \
    "chmod 777 $f && setpriv --reuid 5002 --regid 5000 --clear-groups cat $f"
chmod 644 $f

echo "== nfs4_setfacl on a file from the client"
as 5001 nfs4_setfacl -a A::5002:r $f; echo "nu1 nfs4_setfacl rc=$?"
nfs4_setfacl -a A::5002:r $f; echo "root nfs4_setfacl rc=$?"
nfs4_setfacl -a A:fdi:5002:r $M/d/; echo "root nfs4_setfacl on the directory rc=$?"
nfs4_setfacl -x A:fdi:5002:r $M/d/; echo "root nfs4_setfacl -x on the directory rc=$?"

echo "== tools that save, copy and unpack, as nu1 over NFS"
W=$M/d
as 5001 sh -c "printf 'one\n' > $W/v"
# vim writes the new file, renames over the old one or writes in place,
# then sets the mode and times of the old one.
for bc in yes no auto; do
	as 5001 env HOME=/tmp vim -u NONE -i NONE -n -E -s \
	    -c "set backupcopy=$bc" -c 'normal Gotwo' -c wq $W/v
	echo "vim backupcopy=$bc rc=$? $(as 5001 cat $W/v | wc -l) lines" \
	    "mode $(stat -c %a $S/d/v)"
done
# the same by hand: write aside, copy the mode, rename over
as 5001 sh -c "cp $W/v $W/.v.tmp && echo three >> $W/.v.tmp &&
    chmod --reference=$W/v $W/.v.tmp && mv $W/.v.tmp $W/v"
echo "write-aside-and-rename rc=$?"
as 5001 cp -p $W/v $W/v2; echo "cp -p rc=$?"
ls -ln $S/d/v $S/d/v2
mkdir -p /tmp/tsrc/sub && echo a > /tmp/tsrc/a && echo b > /tmp/tsrc/sub/b
chmod 600 /tmp/tsrc/a; chmod 755 /tmp/tsrc/sub
chown -R 5001:5000 /tmp/tsrc
(cd /tmp && tar -cf /tmp/t.tar tsrc)
chmod 644 /tmp/t.tar
as 5001 tar -xpf /tmp/t.tar -C $W; echo "tar -xp as nu1 rc=$?"
tar -xpf /tmp/t.tar -C $W; echo "tar -xp as root rc=$?"
ls -lnR $S/d/tsrc
as 5001 rsync -a /tmp/tsrc/ $W/rs/; echo "rsync -a as nu1 rc=$?"
rsync -a /tmp/tsrc/ $W/rs2/; echo "rsync -a as root rc=$?"
rsync -aA /tmp/tsrc/ $W/rs3/ 2>&1 | head -3; echo "rsync -aA as root rc=${PIPESTATUS[0]}"
ls -lnR $S/d/rs
echo "nu2 reads an unpacked file: $(as 5002 cat $W/tsrc/a 2>&1)"

# Time from a server-side ACL change until the client gives the new
# answer, for access(2) and open(2).  One long-lived shell as nu2 does
# the checks: Linux does not trust an ACCESS cache entry older than the
# caller's login, so a new process for every check would never see the
# cache.
T=/run/aclscope-flip
mkdir -p $T
chmod 1777 $T
# watch <test|cat> <want rc> <wait before change> <server command>
watch() {
	rm -f $T/t
	setpriv --reuid 5002 --regid 5000 --clear-groups bash -c '
		f=$1; how=$2; want=$3; out=$4; pre=$5
		if [ $how = test ]; then test -r $f; else cat $f >/dev/null 2>&1; fi
		end=$((SECONDS + pre + 150))	# 150 s after the change
		while [ $SECONDS -lt $end ]; do
			if [ $how = test ]; then test -r $f; else cat $f >/dev/null 2>&1; fi
			[ $? -eq $want ] && { date +%s.%N > $out; exit 0; }
			sleep 0.05
		done' _ $f $1 $2 $T/t $3 &
	pid=$!
	sleep $3
	sh -c "$4"
	t0=$(date +%s.%N)
	wait $pid
	if [ -s $T/t ]; then
		echo "$(cat $T/t) - $t0" | bc
	else
		echo never
	fi
}
grant="nfs4_setfacl -a A:fdi:5002:r $d"
revoke="nfs4_setfacl -x A:fdi:5002:r $d"
for how in test cat; do
	echo "== [default] grant $how seconds: $(watch $how 0 2 "$grant")"
	echo "== [default] revoke $how seconds: $(watch $how 1 2 "$revoke")"
done
for o in actimeo=10 actimeo=30 noac; do
	mnt $o
	echo "== [$o] grant test seconds: $(watch test 0 2 "$grant")"
	echo "== [$o] revoke test seconds: $(watch test 1 2 "$revoke")"
done
# The client lengthens the attribute cache of a file that does not
# change, from acregmin (3) up to acregmax (60).  Poll 100 seconds
# before the change.
mnt ""
echo "== [default, polled 100 s first] grant test seconds:" \
    "$(watch test 0 100 "$grant")"
echo "== [default, polled 100 s first] revoke test seconds:" \
    "$(watch test 1 100 "$revoke")"

echo "== rename and hard link across directories from the client"
e=$S/e
mkdir $e
chmod 0700 $e
nfs4_setfacl -s A::OWNER@:rwaDdxtTnNcCoy $e
nfs4_setfacl -a A:fdi:5002:rtncy $e
nfs4_setfacl -a A:d:5002:xtncy $e
nfs4_setfacl -a A:d:5001:waxtncy $e
ck no "nu2 reads d/f before the rename" as 5002 cat $f
ck ok "nu1 mv d/f e/f" as 5001 mv $f $M/e/f
ck ok "nu2 reads e/f right after" as 5002 cat $M/e/f
as 5001 sh -c ": > $M/d/g"
ck no "cross-directory ln" ln $M/d/g $M/e/g
ln $M/d/g $M/e/g 2>&1 | head -1
ck ok "same-directory ln" ln $M/d/g $M/d/g2

umount $M

# nfsd passes the owner of a file for reads and writes without asking
# the filesystem (NFSD_MAY_OWNER_OVERRIDE).  pynfs sends READ and WRITE
# under the anonymous stateid with no OPEN or ACCESS before them.  Under
# aclscope=directory the owner has only what the directory gives; under
# aclscope=file the pass stays as it was.
echo "== owner override"
zfs create -o aclscope=file tank/pt && chmod 1777 $B/tank/pt
o=$S/o
mkdir $o
nfs4_setfacl -s A::OWNER@:rwaDdxtTnNcCoy,A:d:5003:xtncy $o
for x in $o $B/tank/pt; do
	echo secret > $x/r; : > $x/w; chown 5003:5000 $x/r $x/w
done
chmod 0666 $o/r $o/w
chmod 0000 $B/tank/pt/r $B/tank/pt/w
P=/opt/pynfs/nfs4.0	# built and given st_ownerov.py by the workflow
ov() { OVDIR=$1 python3 $P/testserver.py --secure --maketree --uid 5003 --gid 5000 \
    127.0.0.1:/pt OWNOV1 OWNOV2 2>&1 | tee $out/pynfs-${1%%/*}.txt | grep -E '(READ|WRITE) status'; }
echo "== auth.unix.ip and exports before pynfs"
cat /proc/net/rpc/auth.unix.ip/content
exportfs -v
cat /proc/fs/nfsd/exports
ps -e -o pid,args | grep -E '[r]pc\.|[n]fsd'
r=$(ov afs/o); echo "$r"
case "$r" in *NFS4_OK*) echo "FAIL: owner passed under aclscope=directory";;
*NFS4ERR_ACCESS*) echo "PASS: owner refused under aclscope=directory";;
*) echo "FAIL: owner test did not run";; esac
r=$(ov pt); echo "$r"
case "$r" in *ACCESS*|"") echo "FAIL: owner pass under aclscope=file";;
*) echo "PASS: owner pass kept under aclscope=file";; esac
[ -s $o/w ] && echo "FAIL: w written under aclscope=directory"
echo "PASS: nfs done"
