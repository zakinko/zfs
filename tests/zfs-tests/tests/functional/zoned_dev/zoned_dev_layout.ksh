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

. $STF_SUITE/tests/functional/zoned_dev/zoned_dev.kshlib

#
# DESCRIPTION:
# A pool on host-managed devices puts its labels in zone 0 only, lines
# its metaslabs up with the zones, activates zoned_vdevs, and survives
# export and import.  The layouts it cannot serve are refused.
#
# STRATEGY:
# 1. Create a pool on one device and on a mirror of two.
# 2. Check zone_shift, metaslab_shift and feature@zoned_vdevs.
# 3. Write, export, import and scrub; the data must come back intact.
# 4. Labels 0 and 1 are valid; nothing was written at the end.
# 5. Mixed mirrors, raidz, log, attach, initialize, trim and removal
#    are refused.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	poolexists $TESTPOOL1 && destroy_pool $TESTPOOL1
	rm -f $TEST_BASE_DIR/zoned_plain
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "A pool on host-managed devices is laid out by zones."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

typeset a=$(zoned_dev_create zfszda 1024 64 4)
typeset b=$(zoned_dev_create zfszdb 1024 64 4)
typeset c=$(zoned_dev_create zfszdc 1024 64 4)
[[ -b $a && -b $b && -b $c ]] || log_fail "no zoned devices"
log_must zoned_rig_refuses $a $((8 * 64 * 2048 + 1))
log_must truncate -s 1G $TEST_BASE_DIR/zoned_plain

for layout in "$a" "mirror $a $b"; do
	log_must zpool create -f $TESTPOOL $layout
	log_must eval "zdb -C $TESTPOOL | grep -q 'zone_shift: 26'"
	log_must eval "zdb -C $TESTPOOL | grep -q 'metaslab_shift: 26'"
	[[ $(get_pool_prop feature@zoned_vdevs $TESTPOOL) == "active" ]] || \
	    log_fail "zoned_vdevs is not active"

	log_must dd if=/dev/urandom of=/$TESTPOOL/f bs=1M count=24
	typeset sum=$(xxh128digest /$TESTPOOL/f)
	log_must zpool export $TESTPOOL
	log_must zpool import -d /dev $TESTPOOL
	[[ $(xxh128digest /$TESTPOOL/f) == $sum ]] || log_fail "data changed"
	log_must zpool scrub -w $TESTPOOL
	log_must check_pool_status $TESTPOOL "errors" "No known data errors"

	# Labels 0 and 1 only.
	log_must eval "zdb -l $a | grep -q 'labels = 0 1 $'"
	log_must zpool destroy $TESTPOOL
	log_must blkzone reset $a
	log_must blkzone reset $b
done

log_mustnot zpool create -f $TESTPOOL mirror $a $TEST_BASE_DIR/zoned_plain
log_mustnot zpool create -f $TESTPOOL raidz $a $b $c
log_must truncate -s 1G $TEST_BASE_DIR/zoned_plain
log_must zpool create -f $TESTPOOL1 $TEST_BASE_DIR/zoned_plain
log_mustnot zpool add -f $TESTPOOL1 log $a
log_mustnot zpool attach -f $TESTPOOL1 $TEST_BASE_DIR/zoned_plain $a
log_must zpool destroy $TESTPOOL1

log_must zpool create -f $TESTPOOL $a
log_mustnot zpool attach -f $TESTPOOL $a $b
log_mustnot zpool initialize $TESTPOOL
log_mustnot zpool trim $TESTPOOL
log_must zpool add -f $TESTPOOL $b
log_mustnot zpool remove $TESTPOOL $b
log_must zpool destroy $TESTPOOL

log_pass "A pool on host-managed devices is laid out by zones."
