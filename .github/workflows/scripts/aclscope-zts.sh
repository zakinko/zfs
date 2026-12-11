#!/bin/sh
# Run the aclscope tests of ZTS as an unprivileged user with sudo.
set -ux
what=$1
out=/var/tmp/aclscope-out
mkdir -p $out
chmod 755 /usr/local/share/zfs
/usr/local/sbin/zfs get -H aclscope 2>&1 | head -1 | tee $out/prop.txt
sudo -u zts -i env PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin \
    /usr/local/share/zfs/zfs-tests.sh -vx -s 2G -T aclscope \
    >$out/zts-$what.txt 2>&1
rc=$?
cp -R /var/tmp/test_results $out/ 2>/dev/null || true
grep -E '^Test|PASS|FAIL' $out/zts-$what.txt | tail -20
# Each test log, so the reason of a FAIL can be read without the tarball
for f in /var/tmp/test_results/current/log 2>/dev/null; do :; done
find /var/tmp/test_results -name merged -path '*aclscope*' \
    -exec sh -c 'echo "== $1"; cat "$1"' _ {} \; > $out/zts-$what-logs.txt
echo "rc $rc"
# 'before' is expected to fail; the step result is read from the log
[ "$what" = before ] && exit 0
exit $rc
