#!/bin/sh
# Inside the FreeBSD VM: put the libc and header change of
# freebsd-acl-afs-bits.diff into /usr/src and /usr/include, build
# setfacl and getfacl with it in place of the base ones, then build
# OpenZFS from this tree against those headers and load it.
set -eux
what=$1
out=/var/tmp/aclscope-out
mkdir -p $out
export ASSUME_ALWAYS_YES=YES MAKE=gmake
pkg install -y autoconf automake autotools gettext-runtime git gmake \
    ksh libtool pkgconf python3 sudo fio rsync bash coreutils >/dev/null
rel=$(freebsd-version -k | sed 's/-p[0-9]*$//')
fetch -q -o /var/tmp/src.txz \
    "https://download.freebsd.org/releases/amd64/$rel/src.txz"
tar -C / -xf /var/tmp/src.txz usr/src/sys usr/src/lib/libc \
    usr/src/bin/setfacl usr/src/bin/getfacl
rm -f /var/tmp/src.txz

# The warnings of the libc files the patch touches, at the flags of
# WARNS=6 (share/mk/bsd.sys.mk), before and after it.
P=/usr/src/lib/libc/posix1e
W6="-W -Wall -Wstrict-prototypes -Wmissing-prototypes -Wpointer-arith
    -Wreturn-type -Wcast-qual -Wwrite-strings -Wswitch -Wshadow
    -Wunused-parameter -Wcast-align -Wchar-subscripts -Wnested-externs
    -Wold-style-definition -Wno-pointer-sign
    -Wmissing-variable-declarations -Wthread-safety -Wno-empty-body
    -Wno-string-plus-int -Wno-unused-const-variable"
warns() {
	for f in acl_support_nfs4.c acl_set.c acl_perm.c; do
		cc -c -o /dev/null $W6 -D_ACL_PRIVATE -I/usr/src/lib/libc/include -I$P $P/$f \
		    2>&1 | sed "s,^$P/,,"
	done
}
warns > $out/libc-warns-before.txt
patch -d /usr/src -p1 -f -i \
    $PWD/.github/workflows/scripts/freebsd-acl-afs-bits.diff </dev/null
cp /usr/src/sys/sys/acl.h /usr/include/sys/acl.h
warns > $out/libc-warns-after.txt
echo "libc warnings at WARNS=6: before $(grep -c 'warning:' \
    $out/libc-warns-before.txt) after $(grep -c 'warning:' \
    $out/libc-warns-after.txt)" | tee $out/libc-warns.txt
diff $out/libc-warns-before.txt $out/libc-warns-after.txt \
    >> $out/libc-warns.txt || true

srcs=$(ls $P/acl_*.c | grep -v acl_compat.c)
for t in setfacl getfacl; do
	cc -O2 -D_ACL_PRIVATE -I/usr/src/lib/libc/include -I$P -o /var/tmp/$t \
	    /usr/src/bin/$t/*.c $srcs
	install -m 555 /var/tmp/$t /bin/$t
done
mkdir -p /var/tmp/t && touch /var/tmp/t/x
setfacl -a 0 user:root:r+k:allow /var/tmp/t/x 2>&1 | tee $out/ufs-setfacl.txt \
    || true
getfacl /var/tmp/t/x | tee -a $out/ufs-setfacl.txt

dbg=--enable-debug
[ "$what" = after ] || dbg=
./autogen.sh >$out/autogen.log 2>&1
./configure --prefix=/usr/local --with-libintl-prefix=/usr/local $dbg \
    >$out/configure.log 2>&1
git config --global --add safe.directory "$PWD"
gmake -j$(sysctl -n hw.ncpu) >$out/build.log 2>&1 || {
	tail -50 $out/build.log; exit 1; }
grep -E '(zfs_acl|zfs_vnops_os|spl_acl)\.c.*warning' $out/build.log \
    > $out/module-warnings.txt || true
echo "module warnings in the touched files: $(wc -l < \
    $out/module-warnings.txt)"
grep -c ACL_AFS_BITS /usr/src/sys/sys/acl.h
gmake install >$out/install.log 2>&1
kldstat -n zfs && kldunload zfs || true
kldstat -n openzfs && kldunload openzfs || true
kldload /boot/modules/openzfs.ko
mod=$(sysctl -n vfs.zfs.version.module)
tool=$(/usr/local/sbin/zfs version | head -1)
echo "module $mod tool $tool" | tee $out/version.txt
if kldstat -n zfs.ko >/dev/null 2>&1; then exit 1; fi
kldstat -n openzfs.ko
pw useradd zts -m -s /bin/sh || true
echo 'zts ALL=(ALL) NOPASSWD: ALL' > /usr/local/etc/sudoers.d/zts
