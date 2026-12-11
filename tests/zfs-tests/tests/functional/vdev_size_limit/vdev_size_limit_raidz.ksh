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
# A raidz vdev whose devsize_limit has been lowered accepts smaller devices
# in replaces, and its data survives.
#
# STRATEGY:
# 1. Create a raidz1 of three 2G files and write some data.
# 2. Check that a 1.5G file cannot replace one of them.
# 3. Set devsize_limit past the last metaslab in use.
# 4. Replace every child with a 1.5G file.
# 5. Scrub, export, import and check the data and the space maps.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit lets a raidz take smaller devices"

vsl_mkfiles $VSL_BIG a b c
vsl_mkfiles $((VSL_BIG * 3 / 4)) d e f
log_must zpool create -f $TESTPOOL raidz1 $VSL_DIR/a $VSL_DIR/b $VSL_DIR/c
log_must zfs create $TESTPOOL/fs
log_must dd if=/dev/urandom of=/$TESTPOOL/fs/file bs=1M count=64
typeset sum=$(xxh128digest /$TESTPOOL/fs/file)
log_must zpool sync $TESTPOOL

log_mustnot zpool replace $TESTPOOL $VSL_DIR/a $VSL_DIR/d

typeset mss=$(vsl_ms_size $TESTPOOL)
typeset last=$(vsl_last_used_ms $TESTPOOL)
typeset limit=$(((last + 2) * mss))
log_note "metaslab size $mss, last used $last, limit $limit"
if (( limit > 3 * VSL_BIG / 2 )); then
	log_unsupported "metaslab $last in use"
fi

typeset vdev=raidz1-0
log_must zpool set devsize_limit="$(vsl_devsize $limit 3)" $TESTPOOL $vdev
# The size property of a raidz vdev leaves out parity, and the limit
# does not, so count the metaslabs that are left instead.
log_must test "$(vsl_ms_count $TESTPOOL)" = "$((limit / mss))"

log_must zpool replace -w $TESTPOOL $VSL_DIR/a $VSL_DIR/d
log_must zpool replace -w $TESTPOOL $VSL_DIR/b $VSL_DIR/e
log_must zpool replace -w $TESTPOOL $VSL_DIR/c $VSL_DIR/f

log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must test "$(vsl_ms_count $TESTPOOL)" = "$((limit / mss))"
log_must test "$(xxh128digest /$TESTPOOL/fs/file)" = "$sum"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true
log_must zdb -mm $TESTPOOL

log_pass "devsize_limit lets a raidz take smaller devices"
