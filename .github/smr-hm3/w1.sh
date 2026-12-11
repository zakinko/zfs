#!/bin/bash
# Rebuild the module with W=1 and fail on any warning on a line the
# branch added or changed.
set -u
base=2844ce14c
touch $(git diff --name-only --diff-filter=AM $base HEAD -- 'module/*.c')
# The rest of the tree is not W=1 clean, so do not stop at its warnings.
make -k -C module W=1 KCFLAGS=-Wno-error >w1.log 2>&1 || true
echo "W=1: $(grep -c ': warning' w1.log) warnings in all, $(grep -c ' CC ' w1.log) files compiled"; grep -E " CC .*(vdev_zoned|metaslab|zio)\.o" w1.log
git diff -U0 $base HEAD -- module include | python3 -c '
import re, sys
changed = {}
f = None
for l in sys.stdin:
    if l.startswith("+++ b/"):
        f = l[6:].strip()
    m = re.match(r"@@ -\S+ \+(\d+)(?:,(\d+))? @@", l)
    if m and f:
        s, n = int(m.group(1)), int(m.group(2) or 1)
        changed.setdefault(f, set()).update(range(s, s + n))
bad = 0
for l in open("w1.log", errors="replace"):
    m = re.search(r"([\w/.-]+):(\d+):\d+: warning", l)
    if not m:
        continue
    path, line = m.group(1), int(m.group(2))
    for f, lines in changed.items():
        if path.endswith(f) and line in lines:
            print(l.rstrip()); bad = 1
sys.exit(bad)
'
