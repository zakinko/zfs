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
# Zones that are mostly garbage have their remaining blocks rewritten
# elsewhere, and are then reset.
#
# STRATEGY:
# 1. With collection off, write two files at once into the same zones
#    and remove one: the zones are half garbage and cannot be reset.
# 2. Turn collection on: blocks are rewritten and most zones reset.
# 3. The remaining file is intact and the pool scrubs clean.
#

verify_runnable "global"

typeset PCT=$(get_tunable ZONED_GC_PCT)

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_GC_PCT $PCT
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "Mostly empty zones are collected."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1
log_must set_tunable32 ZONED_GC_PCT 0

typeset a=$(zoned_dev_create zfszda 1024 64 3)
[[ -b $a ]] || log_fail "no zoned device"

log_must zpool create -f -O recordsize=128k $TESTPOOL $a
dd if=/dev/urandom of=/$TESTPOOL/a bs=128k count=1600 2>/dev/null &
dd if=/dev/urandom of=/$TESTPOOL/b bs=128k count=1600 2>/dev/null &
wait
log_must zpool sync $TESTPOOL
typeset sum=$(xxh128digest /$TESTPOOL/b)
log_must rm /$TESTPOOL/a
typeset i
for i in 1 2 3 4 5 6; do
	log_must zpool sync -f $TESTPOOL
done
typeset before=$(zoned_seq_busy $a)
log_note "$before zones written, half garbage"
[[ $before -ge 6 ]] || log_fail "only $before zones written"

typeset blocks=$(cat /sys/module/zfs/parameters/zfs_zoned_gc_blocks)
log_must set_tunable32 ZONED_GC_PCT 30
typeset after=$before
for i in $(seq 1 60); do
	sleep 2
	zpool sync -f $TESTPOOL
	after=$(zoned_seq_busy $a)
	(( after * 3 <= before * 2 )) && break
done
log_note "$after zones written after collection," \
    "$(( $(cat /sys/module/zfs/parameters/zfs_zoned_gc_blocks) - blocks ))" \
    "blocks rewritten"
(( after * 3 <= before * 2 )) || log_fail "zones were not collected"

[[ $(xxh128digest /$TESTPOOL/b) == $sum ]] || log_fail "b changed"
log_must zpool export $TESTPOOL
log_must zpool import -d /dev $TESTPOOL
[[ $(xxh128digest /$TESTPOOL/b) == $sum ]] || log_fail "b changed"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "Mostly empty zones are collected."
