#!/bin/sh
# Run the aclscope tests against master's code: put back every file
# outside tests/ and .github/ that the branch changed, and make the
# property setting a no-op so the tests reach the behaviour they check.
set -eu
base=d77312f928e722b38e16ad882f312bfee40ddbe2
git diff --name-only "$base" HEAD -- . ':!tests' ':!.github' |
    xargs git checkout "$base" --
lib=tests/zfs-tests/tests/functional/acl/aclscope/aclscope.kshlib
sed -i -e 's/log_must zfs set aclscope=directory .*/:/' \
    -e 's/log_must zfs inherit aclscope .*/:/' "$lib"
grep -n '^	:$' "$lib"
git status --short
git diff --stat "$base" -- . ':!tests' ':!.github'
