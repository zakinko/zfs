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
# Copyright (c) 2026, Showta Ishizaki
#

# DESCRIPTION:
#	A pool works without its cold vdev, but for the data that is there.
#
# STRATEGY:
#	1. Take the vdev away while the pool is exported.  The pool must
#	   import, read other data, and take writes.
#	2. Reads of cold data must fail and not hang, and must not be taken
#	   for damage.  Cold files can be deleted.
#	3. Nothing moves to a vdev that isn't there.
#	4. Bring it back.  The data must be there again, without a trace.
#	5. The same while the pool is in use.
#

. $STF_SUITE/tests/functional/coldtier/coldtier.kshlib

verify_runnable "global"

function cleanup
{
	[[ -e $COLD_DIR/away ]] && mv $COLD_DIR/away $COLD_DIR/cold
	poolexists $COLD_POOL && zpool clear $COLD_POOL
	cold_cleanup
}

log_assert "A pool works without its cold vdev"
log_onexit cleanup

cold_setup
cold_file a
cold_file b
cold_file gone
typeset suma=$(xxh128digest $COLD_MNT/a) sumb=$(xxh128digest $COLD_MNT/b)
log_must zfs rewrite -P -T cold $COLD_MNT/a $COLD_MNT/gone
cold_settle

log_must zpool export $COLD_POOL
log_must mv $COLD_DIR/cold $COLD_DIR/away
log_must zpool import -d $COLD_DIR $COLD_POOL
log_must zpool status -v $COLD_POOL
log_must test "$(get_pool_prop health $COLD_POOL)" = DEGRADED

function without_cold
{
	cold_check b $sumb
	log_mustnot timeout 60 dd if=$COLD_MNT/a of=/dev/null bs=1M
	cold_file $1
	log_must test "$(get_pool_prop health $COLD_POOL)" = DEGRADED
	log_must eval "zpool status -v $COLD_POOL | grep 'No known data errors'"
}

without_cold c
log_must rm $COLD_MNT/gone
cold_settle
# With the class gone, the command gives up in the end; don't wait for that.
timeout 5 zfs rewrite -P -T cold $COLD_MNT/b && log_fail "moved to nowhere"
cold_check b $sumb

log_must zpool export $COLD_POOL
log_must mv $COLD_DIR/away $COLD_DIR/cold
log_must zpool import -d $COLD_DIR $COLD_POOL
log_must test "$(get_pool_prop health $COLD_POOL)" = ONLINE
cold_check a $suma
log_must zfs rewrite -P -T cold $COLD_MNT/b
cold_drop_cache
cold_check b $sumb

# Now under way.
log_must zfs rewrite -P -T normal $COLD_MNT/b
cold_settle
log_must zpool offline -f $COLD_POOL $COLD_DIR/cold
cold_drop_cache
without_cold d
log_must zpool clear $COLD_POOL
log_must wait_vdev_state $COLD_POOL $COLD_DIR/cold ONLINE 30
cold_check a $suma
log_must zpool scrub -w $COLD_POOL
log_must check_pool_status $COLD_POOL "errors" "No known data errors"

log_must zpool export $COLD_POOL
log_must zdb -bcc -e -p $COLD_DIR $COLD_POOL

log_pass "A pool works without its cold vdev"
