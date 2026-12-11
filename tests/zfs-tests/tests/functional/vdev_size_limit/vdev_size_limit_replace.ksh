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
# A mirror whose devsize_limit has been lowered accepts a smaller device in
# a replace, and keeps its new size across export and import.
#
# STRATEGY:
# 1. Create a mirror of two 2G files.
# 2. Check that a 1.5G file cannot replace one of them.
# 3. Set devsize_limit past the last metaslab in use, but under 1.5G.
# 4. Check that the vdev's size dropped to the limit.
# 5. Replace with the 1.5G file, and then the other side too.
# 6. Export, import, and check the size and the space maps with zdb.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit lets a mirror take a smaller device"

vsl_mkfiles $VSL_BIG a b
vsl_mkfiles $((VSL_BIG * 3 / 4)) c d
log_must zpool create -f $TESTPOOL mirror $VSL_DIR/a $VSL_DIR/b
log_must zpool sync $TESTPOOL

log_mustnot zpool replace $TESTPOOL $VSL_DIR/a $VSL_DIR/c

typeset mss=$(vsl_ms_size $TESTPOOL)
typeset last=$(vsl_last_used_ms $TESTPOOL)
typeset limit=$(((last + 2) * mss))
log_note "metaslab size $mss, last used $last, limit $limit"
if (( limit > VSL_BIG / 2 )); then
	log_unsupported "metaslab $last in use on a new pool"
fi

typeset vdev=mirror-0
log_must zpool set devsize_limit="$(vsl_devsize $limit 1)" $TESTPOOL $vdev
log_must test "$(zpool get -Hp -o value devsize_limit $TESTPOOL $vdev)" = \
    "$(vsl_devsize $limit 1)"
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$limit"

log_must zpool replace -w $TESTPOOL $VSL_DIR/a $VSL_DIR/c
log_must zpool replace -w $TESTPOOL $VSL_DIR/b $VSL_DIR/d
log_must check_pool_status $TESTPOOL state ONLINE true

log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$limit"
log_must test "$(zpool get -Hp -o value devsize_limit $TESTPOOL $vdev)" = \
    "$(vsl_devsize $limit 1)"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true
log_must zdb -mm $TESTPOOL

log_pass "devsize_limit lets a mirror take a smaller device"
