#!/bin/bash
# Called when the tests run too long: show where things are stuck.
echo "##### hang report"
ps -eo pid,stat,wchan:32,cmd | awk '$2 ~ /D/' | head -40
for p in $(ps -eo pid,stat | awk '$2 ~ /D/ {print $1}') $(pgrep txg_sync); do
	echo "== $p $(cat /proc/$p/comm)"; cat /proc/$p/stack
done
echo "##### dbgmsg"
grep -v "^timestamp" /proc/spl/kstat/zfs/dbgmsg | tail -150
echo "##### test results"
find /var/tmp/test_results -type f | head -20
for f in $(find /var/tmp/test_results -type f -path '*zoned*' | sort); do
	echo "=== $f"; tail -80 $f
done
timeout 10 zpool status -v 2>&1 | head -40
