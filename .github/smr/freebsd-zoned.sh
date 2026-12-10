#!/bin/sh
# Inside a FreeBSD VM: build OpenZFS from the tree, then show that a da(4)
# disk in drive managed zone mode reads as zoned=drive-managed, on the
# whole disk and through a GPT partition.
#
# The disk is a CTL ramdisk LUN seen through the camsim frontend.  CTL
# does not report a ZONED value, so the kern.cam.da.N.quirks tunable sets
# DA_Q_SMR_DM (0x80, sys/cam/scsi/scsi_da.c), the quirk da(4) uses for
# drive managed disks that do not report themselves.  daregister() reads
# the tunable when the disk attaches, so kenv before the LUN appears is
# enough.
set -ex
pkg install -y autoconf automake autoconf-archive gettext-runtime gmake libtool \
    python3 pkgconf >/dev/null
if [ ! -f /usr/src/sys/conf/newvers.sh ]; then
	r=$(freebsd-version -k | sed 's/-p[0-9]*$//')
	fetch -q -o /var/tmp/src.txz https://download.freebsd.org/releases/amd64/$r/src.txz
	tar -C / -xf /var/tmp/src.txz
fi
./autogen.sh >/dev/null
env MAKE=gmake ./configure --with-config=all >/dev/null
gmake -s -j$(sysctl -n hw.ncpu) 2>&1 | tee build.log | grep -E 'vdev_geom|warning:|error:' || true
! grep -E 'vdev_geom\.c:.*(warning|error):' build.log
gmake -s install >/dev/null
KO=$(find module -name '*.ko' | head -1)
echo "module $KO"
kldload ./$KO
ZPOOL=/usr/local/sbin/zpool

for u in 0 1 2 3 4 5 6 7; do kenv kern.cam.da.$u.quirks=0x80; done
kldload ctl || true
ctladm create -b ramdisk -s 268435456
ctladm port -o on -t camsim || ctladm port -o on -p 0
sleep 3
camcontrol devlist
DA=$(camcontrol devlist | awk -F'[(,)]' '/FREEBSD CTL/ {for (i=2;i<=NF;i++) if ($i ~ /^da[0-9]+$/) print $i}' | head -1)
[ -n "$DA" ]
U=${DA#da}
sysctl kern.cam.da.$U.zone_mode
sysctl -n kern.cam.da.$U.zone_mode | grep -q 'Drive Managed'

truncate -s 256m /var/tmp/f1
$ZPOOL create -f zt mirror /dev/$DA /var/tmp/f1
$ZPOOL get -H zoned zt root
$ZPOOL get -H zoned zt mirror-0 $DA /var/tmp/f1
[ "$($ZPOOL get -Ho value zoned zt $DA)" = drive-managed ]
[ "$($ZPOOL get -Ho value zoned zt mirror-0)" = drive-managed ]
[ "$($ZPOOL get -Ho value zoned zt /var/tmp/f1)" = none ]
[ "$($ZPOOL get -Ho value zoned zt root)" = drive-managed ]
# attaching the drive-managed disk again rebuilds sequentially without -s
$ZPOOL detach zt $DA
$ZPOOL events -c
$ZPOOL attach -w zt /var/tmp/f1 /dev/$DA
$ZPOOL events -vH zt | grep 'resilver_type'
$ZPOOL events -vH zt | grep -q 'resilver_type = "sequential"'
$ZPOOL wait -t scrub zt
$ZPOOL destroy zt

gpart create -s gpt $DA
gpart add -t freebsd-zfs $DA
$ZPOOL create -f zt /dev/${DA}p1
$ZPOOL get -H zoned zt ${DA}p1
[ "$($ZPOOL get -Ho value zoned zt ${DA}p1)" = drive-managed ]
$ZPOOL destroy zt
echo "PASS: freebsd zoned"

# ZTS, as an unprivileged user with sudo, as zfs-tests.sh wants
pkg install -y ksh93 sudo bash python3 >/dev/null
pw useradd zts -m -s /bin/sh 2>/dev/null || true
echo 'zts ALL=(ALL) NOPASSWD: ALL' > /usr/local/etc/sudoers.d/zts
chmod a+rx . ..
chown -R zts .
rc=0
for t in cli_root/zpool_get/vdev_get_001_pos cli_root/zpool_get/vdev_get_zoned \
    smr/smr_prop smr/smr_rebuild; do
	sleep 2	# test-runner names its result directory by the second
	su -m zts -c "./scripts/zfs-tests.sh -v -t tests/functional/$t" \
	    >/var/tmp/zts.one 2>&1 || true
	cat /var/tmp/zts.one >> /var/tmp/zts.log
	grep -E '\[(PASS|FAIL|SKIP|KILLED)\]' /var/tmp/zts.one || tail -30 /var/tmp/zts.one
	grep -A80 "$(basename $t) (run as" /var/tmp/test_results/current/log 2>/dev/null |
	    grep -E 'ERROR|NOTE|FAIL' | head -30 || true
done
grep -q 'smr_rebuild.*\[PASS\]' /var/tmp/zts.log
grep -q 'smr_prop.*\[PASS\]' /var/tmp/zts.log
! grep -q '\[FAIL\]' /var/tmp/zts.log
echo "PASS: freebsd zts"
