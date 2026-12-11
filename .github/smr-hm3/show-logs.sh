#!/bin/bash
# Print the log of every zoned test, so the run log shows what was done.
d=$(ls -dt /var/tmp/test_results/*/ 2>/dev/null | head -2)
for f in $(find $d -path '*zoned*' -name merged 2>/dev/null); do
	echo "=================== $f"
	tail -150 $f
done
tail -60 /proc/spl/kstat/zfs/dbgmsg
