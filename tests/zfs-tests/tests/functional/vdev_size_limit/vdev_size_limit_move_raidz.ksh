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
# On a used raidz, with blocks past devsize_limit (some held only by a
# snapshot), the blocks are moved and the vdev shrinks, so that it takes
# smaller devices.
#
# STRATEGY:
# 1. Create a raidz1 of three 2G files and fill it so that its last
#    metaslabs hold blocks of a file system and of its snapshot.
# 2. Check that a 1.5G file cannot replace one child.
# 3. Set devsize_limit to about 3.75G of the 6G (parity included) and wait
#    for the move.
# 4. Check the number of metaslabs, the data, and that the vdev_shrink
#    feature is active.
# 5. Replace every child with 1.5G files, scrub, export, import and
#    check the data of the file system and of the snapshot.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit moves the blocks of a used raidz"

vsl_mkfiles $VSL_BIG a b c
vsl_mkfiles $((VSL_BIG * 3 / 4)) d e f
log_must zpool create -f $TESTPOOL raidz1 $VSL_DIR/a $VSL_DIR/b $VSL_DIR/c
vsl_fill_used $TESTPOOL 1800 4 300
typeset sums=$(vsl_sums $TESTPOOL)

typeset vdev=raidz1-0
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset count=$(vsl_ms_count $TESTPOOL)
typeset keep=$(((VSL_BIG * 3 * 5 / 8) / mss))
typeset limit=$((keep * mss))
typeset past=$(vsl_alloc_from $TESTPOOL $keep)
log_note "metaslabs $count of $mss, keep $keep, allocated past: $past"
if (( past == 0 )); then
	log_unsupported "nothing was written past metaslab $keep"
fi

log_mustnot zpool replace $TESTPOOL $VSL_DIR/a $VSL_DIR/d

log_must zpool set devsize_limit="$(vsl_devsize $limit 3)" $TESTPOOL $vdev
log_must zpool wait -t remove $TESTPOOL
log_must zpool sync $TESTPOOL
typeset after=$(vsl_ms_count $TESTPOOL)
log_note "metaslabs: $count before, $after after"
log_must test "$after" = "$keep"
log_must test "$(get_pool_prop feature@vdev_shrink $TESTPOOL)" = "active"
log_must test "$(vsl_sums $TESTPOOL)" = "$sums"

log_must zpool replace -w $TESTPOOL $VSL_DIR/a $VSL_DIR/d
log_must zpool replace -w $TESTPOOL $VSL_DIR/b $VSL_DIR/e
log_must zpool replace -w $TESTPOOL $VSL_DIR/c $VSL_DIR/f
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true

log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must test "$(vsl_ms_count $TESTPOOL)" = "$keep"
log_must test "$(vsl_sums $TESTPOOL)" = "$sums"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true

# Freeing what was moved frees it at its new place.
log_must zfs destroy -r $TESTPOOL/fs
log_must zpool sync $TESTPOOL
log_must wait_freeing $TESTPOOL
log_must zdb -mm $TESTPOOL

log_pass "devsize_limit moves the blocks of a used raidz"
