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
# After a crash the write pointers of a zoned device can be past what
# the last synced txg allocated, and differ between the sides of a
# mirror.  The pool must import, keep writing without errors, and bring
# both sides to the same write pointers.
#
# STRATEGY:
# 1. Write to a mirror of two zoned devices and export it.
# 2. Stand in for writes of a txg that never synced: append data at the
#    write pointer of every open zone of one side only.
# 3. Import, write more, sync: no write errors, data intact, scrub
#    clean, and the two sides' write pointers equal.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "A zoned mirror recovers from write pointers left by a crash."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

typeset a=$(zoned_dev_create zfszda 1024 64 3)
typeset b=$(zoned_dev_create zfszdb 1024 64 3)
[[ -b $a && -b $b ]] || log_fail "no zoned devices"

log_must zpool create -f $TESTPOOL mirror $a $b
log_must dd if=/dev/urandom of=/$TESTPOOL/f1 bs=1M count=100
typeset sum1=$(xxh128digest /$TESTPOOL/f1)
log_must zpool export $TESTPOOL

typeset n=0 start wp
zoned_open_zones $a | while read start wp; do
	log_must dd if=/dev/urandom of=$a bs=512 count=128 \
	    seek=$((start + wp)) oflag=direct
	(( n += 1 ))
done
[[ $n -gt 0 ]] || log_fail "no open zone to advance"
[[ "$(zoned_wps $a)" != "$(zoned_wps $b)" ]] || log_fail "sides equal"

log_must zpool import -d /dev $TESTPOOL
log_must dd if=/dev/urandom of=/$TESTPOOL/f2 bs=1M count=100
typeset sum2=$(xxh128digest /$TESTPOOL/f2)
log_must zpool sync $TESTPOOL
[[ $(zpool status -p $TESTPOOL | awk '$1 ~ /zfszd/ {e += $4} \
    END {print e+0}') -eq 0 ]] || log_fail "write errors after import"

log_must zpool export $TESTPOOL
log_must zpool import -d /dev $TESTPOOL
[[ $(xxh128digest /$TESTPOOL/f1) == $sum1 ]] || log_fail "f1 changed"
[[ $(xxh128digest /$TESTPOOL/f2) == $sum2 ]] || log_fail "f2 changed"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"
log_must zpool export $TESTPOOL
[[ "$(zoned_wps $a)" == "$(zoned_wps $b)" ]] || \
    log_fail "the sides' write pointers differ"

log_pass "A zoned mirror recovers from write pointers left by a crash."
