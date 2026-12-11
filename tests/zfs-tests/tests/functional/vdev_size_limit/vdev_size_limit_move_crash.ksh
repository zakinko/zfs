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
# A move that is cut off by a crash resumes from the mapping on disk
# after the pool is imported, and the data survives.
#
# STRATEGY:
# 1. Make a used mirror as in vdev_size_limit_move_mirror, and slow
#    down its writes with zinject.
# 2. Set devsize_limit, and once some of the blocks have been copied,
#    freeze the pool (nothing more reaches the disks) and export it.
# 3. Import it, wait for the move to finish, and check the data, the
#    number of metaslabs and a scrub.
#

verify_runnable "global"

function cleanup
{
	set_tunable32 REMOVAL_SUSPEND_PROGRESS 0
	vsl_cleanup
}

# "<copied> <total>" of the move in progress, as zpool status prints them.
function vsl_copied # pool
{
	zpool status $1 | awk '/copied out of/ { print $1, $5; exit }'
}

log_onexit cleanup

log_assert "a move cut off by a crash resumes after import"

vsl_mkfiles $VSL_BIG a b
log_must zpool create -f $TESTPOOL mirror $VSL_DIR/a $VSL_DIR/b
vsl_fill_used $TESTPOOL 900 4 150
typeset sums=$(vsl_sums $TESTPOOL)

typeset mss=$(vsl_ms_size $TESTPOOL)
typeset keep=$(((VSL_BIG * 5 / 8) / mss))
typeset past=$(vsl_alloc_from $TESTPOOL $keep)
log_note "keep $keep metaslabs of $mss, allocated past: $past"
if (( past == 0 )); then
	log_unsupported "nothing was written past metaslab $keep"
fi

log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 1
log_must zpool set devsize_limit="$(vsl_devsize $((keep * mss)) 1)" \
    $TESTPOOL mirror-0

typeset progress=""
for t in 0.1 0.2 0.4 0.8 1.6; do
	log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 0
	sleep $t
	log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 1
	sleep 2
	progress=$(vsl_copied $TESTPOOL)
	set -- $progress
	[[ -n "$1" && "$1" != "0" && "$1" != "0B" ]] && break
done
log_note "copied before the crash: $progress"
set -- $progress
log_must test -n "$1" -a "$1" != "0" -a "$1" != "0B" -a "$1" != "$2"

log_must zpool freeze $TESTPOOL
log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_note "after import: $(vsl_copied $TESTPOOL)"
log_must set_tunable32 REMOVAL_SUSPEND_PROGRESS 0
log_must zpool wait -t remove $TESTPOOL
log_must zpool sync $TESTPOOL
log_must test "$(vsl_ms_count $TESTPOOL)" = "$keep"
log_must test "$(vsl_sums $TESTPOOL)" = "$sums"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true

log_pass "a move cut off by a crash resumes after import"
