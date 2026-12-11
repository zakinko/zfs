#!/bin/bash
# Called when the tests run too long: show where things are stuck.
echo "##### hang report"
ps -eo pid,stat,wchan:32,cmd | awk '$2 ~ /D/' | head -40
for p in $(ps -eo pid,stat | awk '$2 ~ /D/ {print $1}') $(pgrep txg_sync); do
	echo "== $p $(cat /proc/$p/comm)"; cat /proc/$p/stack
done
echo "##### zfs commands"
for p in $(pgrep -f '/zpool |/zfs |/zdb ') $(pgrep -x txg_sync) $(pgrep -x vdev_open); do
	for t in /proc/$p/task/*; do
		echo "== $p $(cat $t/comm) $(cat $t/stat | cut -d' ' -f3)"; cat $t/stack
	done
done
echo "##### every task with a zfs/spl frame that is not idle"
for t in /proc/[0-9]*/task/[0-9]*; do
	st=$(cat $t/stack 2>/dev/null)
	echo "$st" | grep -q "\[zfs\]\|\[spl\]" || continue
	echo "$st" | head -2 | grep -q "taskq_thread\|cv_wait_idle\|txg_thread_wait\|mmp_thread\|zthr_procedure\|spa_thread\|arc_" && continue
	echo "== $t $(cat $t/comm)"; echo "$st" | head -14
done
cat /proc/spl/taskq 2>/dev/null | head -40
echo "##### dbgmsg"
grep -v "^timestamp" /proc/spl/kstat/zfs/dbgmsg | tail -150
echo "##### test log"
grep -v "^\s*$" $(ls -t /var/tmp/test_results/*/log | head -1) | grep -v "kernel:\|systemd\|audit" | tail -120
echo "##### test results"
find /var/tmp/test_results -type f | head -20
for f in $(find /var/tmp/test_results -type f -path '*zoned*' | sort); do
	echo "=== $f"; tail -80 $f
done
timeout 10 zpool status -v 2>&1 | head -40
