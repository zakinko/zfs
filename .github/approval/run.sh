#!/bin/sh
# Run the tests with these tags and print the log of whatever didn't pass.
D=/mnt/zts
rc=0
./scripts/zfs-tests.sh -v -d $D -s 3G -T "$1" >$D/out.txt 2>&1 || rc=$?
grep '^Test.*\[FAIL\]\|^Test.*\[KILLED\]\|^PASS\|^FAIL\|^SKIP\|^KILLED\|^Running Time\|^Percent' $D/out.txt
R=$(ls -d $D/test_results/2* /var/tmp/test_results/2* 2>/dev/null | sort -t/ -k5 | tail -1)
sudo chmod -R a+rX "$R"
[ -d $D/test_results ] || sudo cp -r /var/tmp/test_results $D/
for t in $(grep '\[FAIL\]\|\[KILLED\]' $D/out.txt | sed 's/^Test: \([^ ]*\).*/\1/'); do
	echo "=== $t"
	tail -45 $R/$(basename $t)/merged
done
[ $rc = 0 ] || tail -30 $D/out.txt
exit $rc
