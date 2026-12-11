#!/bin/bash
# cstyle and mancheck on what the branch changed against its base.
set -eu
base=2844ce14c
rc=0
for f in $(git diff --name-only --diff-filter=AM $base HEAD -- '*.c' '*.h'); do
	./scripts/cstyle.pl -cpP $f || rc=1
done
for f in $(git diff --name-only --diff-filter=AM $base HEAD -- 'man/*'); do
	./scripts/mancheck.sh $f || rc=1
done
exit $rc
