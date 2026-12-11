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
# A raidz shrink that runs out of room before the limit after it has
# started is canceled, safely: the blocks stay past the limit, the vdev
# keeps its size, the reason is logged, and the data is intact.
#
# STRATEGY:
# 1. Make a used raidz1 as in vdev_size_limit_move_raidz.
# 2. Set devsize_limit with the copy held back, then fill the space
#    before the limit, and let the copy run.
# 3. zpool status must show the move as canceled, zpool history the
#    cancellation, and the number of metaslabs, the data and a scrub
#    must be as before.
#

verify_runnable "global"

function cleanup
{
	set_tunable32 REMOVAL_SUSPEND_PROGRESS 0
	vsl_cleanup
}

log_onexit cleanup

log_assert "a raidz shrink that runs out of room is canceled"

vsl_mkfiles $VSL_BIG a b c
log_must zpool create -f $TESTPOOL raidz1 $VSL_DIR/a $VSL_DIR/b $VSL_DIR/c
vsl_fill_used $TESTPOOL 1800 4 300
typeset sums=$(vsl_sums $TESTPOOL)
typeset vdev=raidz1-0
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset count=$(vsl_ms_count $TESTPOOL)
typeset keep=$(((VSL_BIG * 3 * 5 / 8) / mss))

log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 1
log_must zpool set devsize_limit="$(vsl_devsize $((keep * mss)) 3)" \
    $TESTPOOL $vdev
log_must test "$(vsl_remove_state $TESTPOOL)" = "in-progress"

# Nothing new goes past the limit, so this fills the space before it.
log_must zfs create -o compression=off $TESTPOOL/filler
dd if=/dev/urandom of=/$TESTPOOL/filler/x bs=1M status=none 2>/dev/null
log_must zpool sync $TESTPOOL

log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 0
typeset state=""
for ((i = 0; i < 120; i++)); do
	state=$(vsl_remove_state $TESTPOOL)
	[[ "$state" != "in-progress" ]] && break
	sleep 1
done
log_note "state: $state; $(zpool status $TESTPOOL | grep -E 'remove:|Removal')"
log_must test "$state" = "canceled"
log_must eval "zpool history -i $TESTPOOL | grep -q 'vdev shrink canceled'"
log_must test "$(vsl_ms_count $TESTPOOL)" = "$count"
log_must test "$(vsl_vim_count $TESTPOOL)" = 0

log_must zfs destroy $TESTPOOL/filler
log_must test "$(vsl_sums $TESTPOOL)" = "$sums"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true
log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must test "$(vsl_sums $TESTPOOL)" = "$sums"

log_pass "a raidz shrink that runs out of room is canceled"
