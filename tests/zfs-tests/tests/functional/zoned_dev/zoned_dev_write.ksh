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
# File and volume data go to the sequential zones of a host-managed
# device, written in write pointer order, by many writers at once, and
# read back intact after export and import.
#
# STRATEGY:
# 1. Create a pool on one device, then on a mirror of two.
# 2. Write more data than the conventional zones hold, from eight
#    writers at once, to files and to a volume.
# 3. The sequential zones must have been written, without a write error
#    (the device refuses any write not at its write pointer).
# 4. Export, import, read back and scrub.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "Data goes to sequential zones in write pointer order."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

typeset a=$(zoned_dev_create zfszda 2048 64 3)
typeset b=$(zoned_dev_create zfszdb 2048 64 3)
[[ -b $a && -b $b ]] || log_fail "no zoned devices"
log_must zoned_rig_refuses $a $((8 * 64 * 2048 + 1))

for layout in "$a" "mirror $a $b"; do
	log_must zpool create -f -O recordsize=128k $TESTPOOL $layout
	log_must zfs create -V 128m -o volblocksize=16k $TESTPOOL/vol
	block_device_wait /dev/zvol/$TESTPOOL/vol

	typeset i
	for i in 1 2 3 4 5 6 7 8; do
		dd if=/dev/urandom of=/$TESTPOOL/f$i bs=128k count=400 \
		    2>/dev/null &
	done
	dd if=/dev/urandom of=/dev/zvol/$TESTPOOL/vol bs=1M count=100 \
	    oflag=direct 2>/dev/null &
	wait
	log_must zpool sync $TESTPOOL

	typeset busy=$(zoned_seq_busy $a)
	log_note "$busy sequential zones written on $a"
	[[ $busy -ge 5 ]] || log_fail "only $busy sequential zones written"
	log_must check_pool_status $TESTPOOL "errors" "No known data errors"
	[[ $(zpool status -p $TESTPOOL | awk '$1 ~ /zfszd/ {e += $4} \
	    END {print e+0}') -eq 0 ]] || log_fail "write errors"

	typeset -A sum
	for i in 1 2 3 4 5 6 7 8; do
		sum[$i]=$(xxh128digest /$TESTPOOL/f$i)
	done
	typeset vsum=$(dd if=/dev/zvol/$TESTPOOL/vol bs=1M count=100 \
	    2>/dev/null | xxh128sum)

	log_must zpool export $TESTPOOL
	log_must zpool import -d /dev $TESTPOOL
	block_device_wait /dev/zvol/$TESTPOOL/vol
	for i in 1 2 3 4 5 6 7 8; do
		[[ $(xxh128digest /$TESTPOOL/f$i) == ${sum[$i]} ]] || \
		    log_fail "f$i changed"
	done
	[[ $(dd if=/dev/zvol/$TESTPOOL/vol bs=1M count=100 2>/dev/null | \
	    xxh128sum) == $vsum ]] || log_fail "the volume changed"
	log_must zpool scrub -w $TESTPOOL
	log_must check_pool_status $TESTPOOL "errors" "No known data errors"
	log_must zpool destroy $TESTPOOL
	for d in $a $b; do
		log_must blkzone reset $d
	done
done

log_pass "Data goes to sequential zones in write pointer order."
