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
# Once the blocks that a shrink moved are freed, they are marked
# obsolete in its mapping, and the mapping is condensed the way that of
# a removed vdev is.
#
# STRATEGY:
# 1. Move the blocks of a used mirror as in vdev_size_limit_move_mirror,
#    and count the entries of its mapping.
# 2. Destroy the file system and its snapshot, and let condensing run.
# 3. The metadata left past the limit is remapped as its parents are
#    rewritten, and the mapping must end up empty.  The pool must import
#    and scrub cleanly.
#

verify_runnable "global"

function cleanup
{
	log_must set_tunable64 CONDENSE_INDIRECT_COMMIT_ENTRY_DELAY_MS 0
	log_must set_tunable64 CONDENSE_INDIRECT_OBSOLETE_PCT 25
	log_must set_tunable64 CONDENSE_MIN_MAPPING_BYTES 131072
	vsl_cleanup
}

log_onexit cleanup

log_assert "the mapping of a shrunk vdev is condensed"

log_must set_tunable64 CONDENSE_INDIRECT_OBSOLETE_PCT 5
log_must set_tunable64 CONDENSE_MIN_MAPPING_BYTES 1

vsl_mkfiles $VSL_BIG a b
log_must zpool create -f $TESTPOOL mirror $VSL_DIR/a $VSL_DIR/b
vsl_fill_used $TESTPOOL 900 4 150
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset keep=$(((VSL_BIG * 5 / 8) / mss))
log_must zpool set devsize_limit="$(vsl_devsize $((keep * mss)) 1)" \
    $TESTPOOL mirror-0
log_must zpool wait -t remove $TESTPOOL
typeset before=$(vsl_vim_count $TESTPOOL)
log_note "mapping entries after the move: $before"
log_must test "$before" -gt 0

log_must zfs destroy -r $TESTPOOL/fs
log_must wait_freeing $TESTPOOL

# What is left is metadata whose parents are rewritten from time to time;
# each rewrite remaps the block pointers into the mapping, as for a
# removed vdev, and a condense drops the entries no longer used.
typeset after=$before
for ((i = 0; i < 120; i++)); do
	log_must zfs create $TESTPOOL/churn
	log_must zfs destroy $TESTPOOL/churn
	after=$(vsl_vim_count $TESTPOOL)
	(( after == 0 )) && break
	sleep 1
done
log_note "mapping entries after freeing: $after (before $before)"
log_must test "$after" -eq 0

log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true
log_must zdb -mm $TESTPOOL

log_pass "the mapping of a shrunk vdev is condensed"
