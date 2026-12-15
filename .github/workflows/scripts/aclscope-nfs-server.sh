#!/bin/sh
# Export an aclscope=directory file system over NFSv4 from the VM, for
# the Linux client on the runner to reach through the NAT on 2049.
set -eux
# The base system has its own zfs(8); use the one just built
export PATH=/usr/local/sbin:/usr/local/bin:$PATH
out=/var/tmp/aclscope-out
mkdir -p $out
pw groupadd nfsg -g 5000 2>/dev/null || true
pw useradd nu1 -u 5001 -g 5000 -m -s /bin/sh 2>/dev/null || true
pw useradd nu2 -u 5002 -g 5000 -m -s /bin/sh 2>/dev/null || true
truncate -s 1G /var/tmp/nfs.img
zpool create -f -O acltype=nfsv4 -O aclinherit=passthrough nfsp \
    /var/tmp/nfs.img
zfs create -o aclscope=directory nfsp/afs
d=/nfsp/afs/d
mkdir $d
chmod 0700 $d
setfacl -b $d
setfacl -a 0 user:nu1:rwpdaARWcs:fdi:allow $d
setfacl -a 0 user:nu1:rwxpDaRcs:d:allow $d
setfacl -a 0 user:nu2:aRcs:fdi:allow $d
setfacl -a 0 user:nu2:xaRcs:d:allow $d
echo hello > $d/f
chown nu1:nfsg $d/f
chmod 0777 /nfsp/afs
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
sockstat -4l | grep 2049 | tee $out/nfs-listen.txt
getfacl $d | tee $out/nfs-server-dacl.txt
getfacl $d/f | tee $out/nfs-server-facl.txt
