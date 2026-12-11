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
# With zfs_zoned_enabled set, the zone report of a host-managed device
# reaches the kernel, and a device without a conventional zone 0 is
# refused with that reason.
#
# STRATEGY:
# 1. Make a device with no conventional zone; create must name the reason.
# 2. Make a device with two conventional zones; the kernel must have seen
#    the report (zone count, size, conventional count in dbgmsg), and still
#    refuse it, as allocation on zoned devices is not there yet.
# 3. Neither may leave a sequential zone written.
#

verify_runnable "global"

function cleanup
{
	poolexists $TESTPOOL && destroy_pool $TESTPOOL
	set_tunable32 ZONED_ENABLED 0
	zoned_dev_destroy_all
}

log_assert "The zone report of a host-managed device reaches the kernel."
log_onexit cleanup

log_must set_tunable32 ZONED_ENABLED 1

typeset dev0=$(zoned_dev_create zfszd0 512 64 0)
[[ -b $dev0 ]] || log_fail "no device for zfszd0"
log_must zoned_rig_refuses $dev0 1

log_mustnot zpool create -f $TESTPOOL $dev0
zpool create -f $TESTPOOL $dev0 2>&1 | grep -q "no place for the labels" || \
    log_fail "create on a device without conventional zones gave no reason"
[[ $(zoned_seq_busy $dev0) -eq 0 ]] || log_fail "zfszd0 was written"

typeset dev2=$(zoned_dev_create zfszd2 512 64 2)
[[ -b $dev2 ]] || log_fail "no device for zfszd2"
log_must zpool events -c
echo 0 > /proc/spl/kstat/zfs/dbgmsg
log_mustnot zpool create -f $TESTPOOL $dev2
log_must eval "grep -q 'zoned: 8 zones of 64M, 2 conventional' \
    /proc/spl/kstat/zfs/dbgmsg"
[[ $(zoned_seq_busy $dev2) -eq 0 ]] || log_fail "zfszd2 was written"
log_pass "The zone report of a host-managed device reaches the kernel."
