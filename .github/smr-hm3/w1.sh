#!/bin/bash
# Rebuild the module with W=1 and fail on any warning in a file the
# branch changed.
set -u
base=2844ce14c
files=$(git diff --name-only --diff-filter=AM $base HEAD -- 'module/*.c' 'include/*.h' | sed 's|.*/||' | sort -u)
touch $(git diff --name-only --diff-filter=AM $base HEAD -- 'module/*.c')
make -C module W=1 >w1.log 2>&1 || { tail -60 w1.log; exit 1; }
bad=0
for f in $files; do
	if grep -E "/$f:[0-9]+:[0-9]+: warning" w1.log; then bad=1; fi
done
echo "W=1: $(grep -c ': warning' w1.log) warnings in all, files checked: $files"
exit $bad
