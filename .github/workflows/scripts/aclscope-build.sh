#!/bin/sh
# Build OpenZFS from this tree inside the FreeBSD VM, replace the base
# zfs.ko with it, and prove the loaded module and tools are this build.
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
tar -C / -xf /var/tmp/src.txz usr/src/sys
rm -f /var/tmp/src.txz
dbg=--enable-debug
[ "$what" = after ] || dbg=
./autogen.sh >$out/autogen.log 2>&1
./configure --prefix=/usr/local --with-libintl-prefix=/usr/local $dbg \
    >$out/configure.log 2>&1
# Build the kernel module at each commit of the series; the Makefiles
# configure made for the tip name test files the early commits lack
git config --global --add safe.directory "$PWD"
tip=$(git rev-parse HEAD)
for c in $(git rev-list --reverse 7fbaf97bc63eda7e97b0f41894044402645188a2..fb6a9689168980a3dfd2f6f3237f944651ad3a19); do
	git checkout -q $c
	echo "== $(git log -1 --format=%s)" >>$out/series.log
	gmake -C module -j$(sysctl -n hw.ncpu) >>$out/series.log 2>&1 || {
		tail -50 $out/series.log; exit 1; }
done
git checkout -q $tip
gmake -j$(sysctl -n hw.ncpu) >$out/build.log 2>&1 || {
	tail -50 $out/build.log; exit 1; }
gmake install >$out/install.log 2>&1
kldstat -n zfs && kldunload zfs || true
kldstat -n openzfs && kldunload openzfs || true
kldload /boot/modules/openzfs.ko
kldstat -v | grep -E 'openzfs|zfs' | head
mod=$(sysctl -n vfs.zfs.version.module)
tool=$(/usr/local/sbin/zfs version | head -1)
echo "module $mod tool $tool" | tee $out/version.txt
kldstat | tee $out/kldstat.txt
# The base zfs.ko must not be the one answering
if kldstat -n zfs.ko >/dev/null 2>&1; then exit 1; fi
kldstat -n openzfs.ko
pw useradd zts -m -s /bin/sh || true
echo 'zts ALL=(ALL) NOPASSWD: ALL' > /usr/local/etc/sudoers.d/zts
