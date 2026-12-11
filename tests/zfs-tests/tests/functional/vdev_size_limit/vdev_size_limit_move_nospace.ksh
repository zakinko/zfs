#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the text of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

#
# Copyright (c) 2026 by Showta Ishizaki. All rights reserved.
#
. $STF_SUITE/tests/functional/vdev_size_limit/vdev_size_limit.kshlib

#
# DESCRIPTION:
# A raidz whose blocks past devsize_limit do not fit in the free space
# before it refuses the limit, with the reason, and is left as it was.
#
# STRATEGY:
# 1. Fill a raidz1 to about nine tenths, so that the metaslabs past a
#    limit at three quarters hold more than is free before it.
# 2. Setting devsize_limit must fail with "do not fit", leave the
#    property unset, start no move, and leave the size as it was.
# 3. The data must be intact.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "a raidz shrink that cannot fit is refused"

vsl_mkfiles $VSL_BIG a b c
log_must zpool create -f -O compression=off $TESTPOOL raidz1 \
    $VSL_DIR/a $VSL_DIR/b $VSL_DIR/c
log_must zfs create -o recordsize=1M $TESTPOOL/fs
log_must dd if=/dev/urandom of=/$TESTPOOL/fs/big bs=1M count=3500 \
    status=none
log_must zpool sync $TESTPOOL
typeset sum=$(xxh128digest /$TESTPOOL/fs/big)

typeset vdev=raidz1-0
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset count=$(vsl_ms_count $TESTPOOL)
typeset size=$(vsl_size $TESTPOOL $vdev)
typeset keep=$(((VSL_BIG * 3 * 6 / 8) / mss))
log_note "metaslabs $count of $mss, keep $keep," \
    "allocated past: $(vsl_alloc_from $TESTPOOL $keep)"

typeset out=$(zpool set devsize_limit="$(vsl_devsize $((keep * mss)) 3)" \
    $TESTPOOL $vdev 2>&1)
log_note "zpool set: $out"
log_must eval "echo '$out' | grep -q 'do not fit'"
log_must test "$(zpool get -Hp -o value devsize_limit $TESTPOOL $vdev)" = "-"
log_must test -z "$(vsl_remove_state $TESTPOOL)"
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$size"
log_must test "$(vsl_ms_count $TESTPOOL)" = "$count"
log_must test "$(xxh128digest /$TESTPOOL/fs/big)" = "$sum"

log_pass "a raidz shrink that cannot fit is refused"
