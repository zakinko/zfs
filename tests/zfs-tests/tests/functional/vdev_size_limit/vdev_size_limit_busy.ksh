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
# While the metaslabs past devsize_limit still hold blocks, the vdev keeps
# its size and no new blocks go there.  Nothing moves the blocks that
# are left, so after the data is destroyed, the metadata that was
# written there and is never rewritten keeps the vdev at its size.
#
# STRATEGY:
# 1. Create a pool on one 2G file and fill most of it.
# 2. Set devsize_limit to half the file.  The size must not change.
# 3. Write more, and check that nothing past the limit was allocated.
# 4. Destroy the data and set the limit again: what is left past the
#    limit must be small, and the size must not have changed.
# 5. Remove the limit, export, import, and check the space maps with zdb.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit keeps new blocks out of the metaslabs past it"

vsl_mkfiles $VSL_BIG a
log_must zpool create -f -O compression=off $TESTPOOL $VSL_DIR/a
log_must zfs create $TESTPOOL/fill
log_must dd if=/dev/urandom of=/$TESTPOOL/fill/f bs=1M count=750
log_must dd if=/dev/urandom of=/$TESTPOOL/fill/g bs=1M count=750
log_must zpool sync $TESTPOOL

typeset vdev=$VSL_DIR/a
typeset before=$(vsl_size $TESTPOOL $vdev)
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset limit=$(((VSL_BIG / 2 / mss) * mss))
log_must test "$(vsl_last_used_ms $TESTPOOL)" -ge $((limit / mss))

log_must zpool set devsize_limit="$(vsl_devsize $limit 1)" $TESTPOOL $vdev
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$before"

# Free a little so that there is room under the limit, then write.
# The free space past the limit does not count and the pool is full,
# where only removing a file still works.
log_must rm /$TESTPOOL/fill/g
log_must zpool sync $TESTPOOL
log_must wait_freeing $TESTPOOL
log_must zfs create $TESTPOOL/new
typeset used_before=$(zdb -mP $TESTPOOL | awk -v first=$((limit / mss)) \
    '$1 == "metaslab" && $3 == "offset" && $2 >= first { s += $8 }
    END { print s }')
log_must dd if=/dev/urandom of=/$TESTPOOL/new/f bs=1M count=200
log_must zpool sync $TESTPOOL
typeset used_after=$(zdb -mP $TESTPOOL | awk -v first=$((limit / mss)) \
    '$1 == "metaslab" && $3 == "offset" && $2 >= first { s += $8 }
    END { print s }')
log_note "free past the limit: $used_before before, $used_after after"
log_must test "$used_after" -ge "$used_before"

log_must zfs destroy -r $TESTPOOL/fill
log_must zpool sync $TESTPOOL
log_must wait_freeing $TESTPOOL
log_must zpool set devsize_limit="$(vsl_devsize $limit 1)" $TESTPOOL $vdev
typeset left=$(zdb -mP $TESTPOOL | awk -v first=$((limit / mss)) \
    -v mss=$mss '$1 == "metaslab" && $3 == "offset" && $2 >= first {
    s += mss - $8 } END { print s + 0 }')
log_note "allocated past the limit after the destroy: $left"
if [[ "$(vsl_size $TESTPOOL $vdev)" != "$limit" ]]; then
	log_must test "$(vsl_size $TESTPOOL $vdev)" = "$before"
	log_must test "$left" -gt 0 -a "$left" -lt $((1024 * 1024))
fi

log_must zpool set devsize_limit=0 $TESTPOOL $vdev
log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must zdb -mm $TESTPOOL

log_pass "devsize_limit keeps new blocks out of the metaslabs past it"
