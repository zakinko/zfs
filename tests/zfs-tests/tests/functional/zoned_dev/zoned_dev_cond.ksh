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
# A sequential zone that the device reports READ ONLY or OFFLINE has no
# valid write pointer and cannot be reset (ZBC-3 r06 5.1.2, 5.8.2
# table 45).  It is never written to and no reset is sent to it.
#
# STRATEGY:
# 1. Make zone 5 of a zoned device offline and zone 6 read only.
# 2. Create a pool on it and let several txgs go by.
# 3. No reset may have been tried, and a write that fills most of the
#    pool must see no write errors.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "Read-only and offline zones are left alone."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

# A device left by an earlier step of the rig would hide this one.
zoned_dev_destroy_all
typeset a=$(zoned_dev_create zfszdcond 1024 64 3)
[[ -b $a ]] || log_fail "no zoned device"
typeset nb=$NULLB_CFG/zfszdcond
[[ -f $nb/zone_offline && -f $nb/zone_readonly ]] || \
    log_unsupported "null_blk cannot set zone conditions"
# 64M zones of 512-byte sectors.
log_must eval "echo $((5 * 131072)) > $nb/zone_offline"
log_must eval "echo $((6 * 131072)) > $nb/zone_readonly"
blkzone report $a | sed -n '6,7p'
# blkzone prints the condition as "zcond:15(of)" and "zcond:13(ro)".
blkzone report $a | grep -q 'zcond:15' || log_fail "zone 5 is not offline"
blkzone report $a | grep -q 'zcond:13' || log_fail "zone 6 is not read only"

log_must zpool create -f $TESTPOOL $a
log_must eval "echo 1 > /proc/spl/kstat/zfs/dbgmsg"
log_must dd if=/dev/urandom of=/$TESTPOOL/f1 bs=1M count=100
typeset i
for i in 1 2 3 4 5 6 7 8; do
	log_must zpool sync -f $TESTPOOL
done
log_must rm /$TESTPOOL/f1
for i in 1 2 3 4 5 6 7 8; do
	log_must zpool sync -f $TESTPOOL
done
typeset tries=$(grep -c "reset of zone [56] failed" \
    /proc/spl/kstat/zfs/dbgmsg)
log_note "$tries failed resets of zones 5 and 6"
[[ $tries -eq 0 ]] || log_fail "$tries resets sent to unusable zones"

log_must dd if=/dev/urandom of=/$TESTPOOL/f2 bs=1M count=600
log_must zpool sync $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"
[[ $(zpool status -p $TESTPOOL | awk '$1 ~ /zfszd/ {e += $4} \
    END {print e+0}') -eq 0 ]] || log_fail "write errors"

log_pass "Read-only and offline zones are left alone."
