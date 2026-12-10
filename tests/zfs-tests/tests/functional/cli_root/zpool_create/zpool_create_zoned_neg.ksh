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

. $STF_SUITE/include/libtest.shlib

#
# DESCRIPTION:
# A host-managed zoned device is refused by 'zpool create', 'zpool add'
# and 'zpool attach', with or without -f, and nothing is written to it.
#
# STRATEGY:
# 1. Make a host-managed null_blk device with conventional zones.
# 2. Check that it really fails a write that is not at the write pointer.
# 3. Try to create, add and attach it; each must fail and say why.
# 4. Check that every sequential zone is still empty.
#

verify_runnable "global"

typeset NB=/sys/kernel/config/nullb/zfszoned
typeset DEV=""

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	rm -f $TEST_BASE_DIR/zoned_vdev
	if [[ -d $NB ]]; then
		echo 0 > $NB/power
		rmdir $NB
	fi
}

modprobe null_blk nr_devices=0 2>/dev/null
[[ -d /sys/kernel/config/nullb ]] || \
    log_unsupported "null_blk with configfs is not available"

log_assert "A host-managed zoned device is refused."
log_onexit cleanup

log_must mkdir $NB
echo 1 > $NB/memory_backed
echo 512 > $NB/size
echo 1 > $NB/zoned
echo 64 > $NB/zone_size
echo 2 > $NB/zone_nr_conv
echo 1 > $NB/power || log_unsupported "null_blk does not support zoned"
block_device_wait
# Newer null_blk names the disk after the configfs item.
if [[ -e /sys/block/zfszoned ]]; then
	DEV=/dev/zfszoned
else
	DEV=/dev/nullb$(cat $NB/index)
fi
[[ -b $DEV ]] || log_fail "no block device for $NB"
[[ $(cat /sys/block/${DEV##*/}/queue/zoned) == "host-managed" ]] || \
    log_fail "$DEV is not host-managed"

# Zone 2 is the first sequential one: 128MiB in.  The rig has to refuse a
# write that is not at the write pointer, or this test proves nothing.
log_mustnot dd if=/dev/zero of=$DEV bs=4k count=1 seek=$((128 * 256 + 1)) \
    oflag=direct

log_must truncate -s $MINVDEVSIZE $TEST_BASE_DIR/zoned_vdev
for opt in "" "-f"; do
	log_mustnot zpool create $opt $TESTPOOL $DEV
	zpool create $opt $TESTPOOL $DEV 2>&1 | \
	    grep -q "host-managed zoned device" || \
	    log_fail "zpool create $opt did not name the reason"
done

log_must zpool create $TESTPOOL $TEST_BASE_DIR/zoned_vdev
for opt in "" "-f"; do
	log_mustnot zpool add $opt $TESTPOOL $DEV
	log_mustnot zpool attach $opt $TESTPOOL $TEST_BASE_DIR/zoned_vdev $DEV
done
log_mustnot eval "zpool status -P $TESTPOOL | grep -q $DEV"

# Every sequential zone still has its write pointer at its start.
typeset busy=$(blkzone report $DEV | grep -v "type: 1(CONVENTIONAL)" | \
    grep -vc "wptr 0x000000")
[[ $busy -eq 0 ]] || log_fail "$busy sequential zones were written"

log_pass "A host-managed zoned device is refused."
