#!/bin/sh
# Run the aclscope tests of ZTS as an unprivileged user with sudo.
# 'before' is expected to fail 010 and 011 only.
set -ux
what=$1
out=/var/tmp/aclscope-out
mkdir -p $out
chmod 755 /usr/local/share/zfs
sudo -u zts -i env PATH=/usr/local/sbin:/usr/local/bin:/sbin:/bin:/usr/sbin:/usr/bin \
    /usr/local/share/zfs/zfs-tests.sh -vx -s 2G -T aclscope \
    >$out/zts-$what.txt 2>&1
rc=$?
grep -E '^Test' $out/zts-$what.txt | tee $out/zts-$what-summary.txt
find /var/tmp/test_results -name merged -path '*aclscope*' \
    -exec sh -c 'echo "== $1"; cat "$1"' _ {} \; > $out/zts-$what-logs.txt
echo "rc $rc"
[ "$what" = after ] && exit $rc
res() { grep "/aclscope_$1_pos " $out/zts-$what.txt | awk '{print $NF}'; }
bad=0
for t in 001 002 003 004 005 006 007 008 009; do
	echo "aclscope_$t before: $(res $t)"
	[ "$(res $t)" = "[PASS]" ] || bad=1
done
for t in 010 011; do
	echo "aclscope_$t before: $(res $t)"
	[ "$(res $t)" = "[FAIL]" ] || bad=1
done
exit $bad
