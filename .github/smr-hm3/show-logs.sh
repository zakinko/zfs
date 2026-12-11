#!/bin/bash
# Print the log of every zoned test, so the run log shows what was done.
d=$(ls -dt /var/tmp/test_results/*/ 2>/dev/null | head -1)
for f in $(find $d -path '*zoned*' -name merged 2>/dev/null); do
	echo "=================== $f"
	cat $f
done
tail -40 /proc/spl/kstat/zfs/dbgmsg
