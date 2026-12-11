#!/bin/bash
# cstyle, mancheck and testscheck on what the branch changed.
set -u
rc=0
c=$(git diff --name-only --diff-filter=AM $BASE HEAD -- '*.c' '*.h')
[ -n "$c" ] && { ./scripts/cstyle.pl -cpP $c || rc=1; }
m=$(git diff --name-only --diff-filter=AM $BASE HEAD -- 'man/*')
[ -n "$m" ] && { ./scripts/mancheck.sh $m || rc=1; }
k=$(git diff --name-only --diff-filter=AM $BASE HEAD -- '*.ksh' '*.kshlib')
[ -n "$k" ] && { shellcheck -s ksh -S warning -e SC2155,SC2034 -x $k || rc=1; }
echo "style rc=$rc"
exit $rc
