#!/bin/bash
# Print the log of every zoned test, so the run log shows what was done.
for f in $(find /var/tmp/test_results -path '*zoned*' -name merged 2>/dev/null | sort); do
	echo "=================== $f"
	tail -150 $f
done
ls /var/tmp/test_results 2>&1 | head
