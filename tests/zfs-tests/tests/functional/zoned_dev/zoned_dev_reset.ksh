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
# A sequential zone whose blocks have all been freed is reset once the
# frees are past the defer window, and is written again from its start.
#
# STRATEGY:
# 1. Fill several zones of a zoned mirror with one file.
# 2. Remove it and let a few txgs go by: the zones must be empty again.
# 3. Write as much again; no write errors, data intact, scrub clean.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "Emptied sequential zones are reset and reused."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

typeset a=$(zoned_dev_create zfszda 1024 64 3)
typeset b=$(zoned_dev_create zfszdb 1024 64 3)
[[ -b $a && -b $b ]] || log_fail "no zoned devices"

log_must zpool create -f $TESTPOOL mirror $a $b
log_must dd if=/dev/urandom of=/$TESTPOOL/f1 bs=1M count=400
log_must zpool sync $TESTPOOL
typeset full=$(zoned_seq_busy $a)
log_note "$full sequential zones written"
[[ $full -ge 6 ]] || log_fail "only $full zones written"

log_must rm /$TESTPOOL/f1
typeset i
for i in 1 2 3 4 5 6; do
	log_must zpool sync -f $TESTPOOL
done
typeset left=$(zoned_seq_busy $a)
log_note "$left sequential zones still written after the frees"
[[ $left -le 1 ]] || log_fail "$left zones were not reset"
[[ "$(zoned_wps $a)" == "$(zoned_wps $b)" ]] || log_fail "sides differ"

# Without the reset there would be no room for this.
log_must dd if=/dev/urandom of=/$TESTPOOL/f2 bs=1M count=400
typeset sum=$(xxh128digest /$TESTPOOL/f2)
log_must zpool sync $TESTPOOL
log_must zpool export $TESTPOOL
log_must zpool import -d /dev $TESTPOOL
[[ $(xxh128digest /$TESTPOOL/f2) == $sum ]] || log_fail "f2 changed"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"
[[ $(zpool status -p $TESTPOOL | awk '$1 ~ /zfszd/ {e += $4} \
    END {print e+0}') -eq 0 ]] || log_fail "write errors"

log_pass "Emptied sequential zones are reset and reused."
