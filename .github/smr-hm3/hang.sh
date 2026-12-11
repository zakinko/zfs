#!/bin/bash
# Called when the tests run too long: show where things are stuck.
echo "##### hang report"
ps -eo pid,stat,wchan:32,cmd | awk '$2 ~ /D/ || /zpool|zfs |txg|dd /' | head -40
for p in $(pgrep -f 'zpool|txg_sync|z_wr'); do echo "== $p $(cat /proc/$p/comm)"; cat /proc/$p/stack; done
zpool status -v 2>&1 | head -40
tail -100 /proc/spl/kstat/zfs/dbgmsg
cat /proc/spl/kstat/zfs/*/txgs 2>/dev/null | tail -5
