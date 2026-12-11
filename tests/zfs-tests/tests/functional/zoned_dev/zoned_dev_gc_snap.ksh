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
# Zones whose live blocks a snapshot holds are still collected: the
# blocks are copied out and remapped, the zones retired and reused under
# new metaslab numbers, across export and import.
#
# STRATEGY:
# 1. With collection off, write two files at once into the same zones,
#    snapshot s1, remove a, snapshot s2 (which holds only b), and destroy
#    s1: the zones are half garbage, and b is held by s2.
# 2. Turn collection on: the zones must be emptied and reused.
# 3. b and its copy in s2 read back intact, before and after export and
#    import, and the pool scrubs clean.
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

log_assert "Zones held by snapshots are collected by remapping."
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
log_must zfs snapshot $TESTPOOL@s1
log_must rm /$TESTPOOL/a
log_must zfs snapshot $TESTPOOL@s2
log_must zfs destroy $TESTPOOL@s1
typeset i
for i in 1 2 3 4 5 6; do
	log_must zpool sync -f $TESTPOOL
done
typeset before=$(zoned_seq_busy $a)
log_note "$before zones written, half garbage, the rest held by s2"
[[ $before -ge 6 ]] || log_fail "only $before zones written"

log_must set_tunable32 ZONED_GC_PCT 30
typeset after=$before
for i in $(seq 1 90); do
	sleep 2
	zpool sync -f $TESTPOOL
	after=$(zoned_seq_busy $a)
	(( after * 3 <= before * 2 )) && break
done
log_note "$after zones written after collection"
grep "zoned" /proc/spl/kstat/zfs/dbgmsg | tail -20
(( after * 3 <= before * 2 )) || log_fail "zones were not collected"

for f in /$TESTPOOL/b /$TESTPOOL/.zfs/snapshot/s2/b; do
	[[ $(xxh128digest $f) == $sum ]] || log_fail "$f changed"
done
log_must zpool export $TESTPOOL
log_must zpool import -d /dev $TESTPOOL
for f in /$TESTPOOL/b /$TESTPOOL/.zfs/snapshot/s2/b; do
	[[ $(xxh128digest $f) == $sum ]] || log_fail "$f changed on import"
done
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

# Write into the reused zones, then free b and s2 through the remap.
log_must dd if=/dev/urandom of=/$TESTPOOL/c bs=1M count=150
log_must zfs destroy $TESTPOOL@s2
log_must rm /$TESTPOOL/b
log_must zpool sync -f $TESTPOOL
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL "errors" "No known data errors"

log_pass "Zones held by snapshots are collected by remapping."
