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

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/smr/smr.kshlib

#
# DESCRIPTION:
# Attaching to a vdev that holds a drive-managed SMR disk resilvers with a
# sequential rebuild unless zfs_rebuild_drive_managed is 0; -s still asks
# for one, and smr=off returns to a healing resilver.
#
# STRATEGY:
# 1. A mirror of two files, smr=auto: attach and replace heal.
# 2. smr=on on one side: attach and replace rebuild sequentially.
# 3. zfs_rebuild_drive_managed=0: they heal again.
# 4. smr=off: they heal.
#

verify_runnable "global"

typeset -a F
for i in 1 2 3 4; do
	F[$i]="$TEST_BASE_DIR/smr-rb$i"
done
SAVED=$(get_tunable REBUILD_DRIVE_MANAGED)

function cleanup
{
	destroy_pool $TESTPOOL1
	rm -f ${F[1]} ${F[2]} ${F[3]} ${F[4]}
	set_tunable32 REBUILD_DRIVE_MANAGED $SAVED
}

#
# Attach F3 to F1, then replace F3 with F4, and check what each did.
#
function check # expected
{
	log_must zpool events -c
	log_must zpool attach -w $TESTPOOL1 ${F[1]} ${F[3]}
	log_must zpool wait -t scrub $TESTPOOL1
	log_must test "$(smr_resilver_type $TESTPOOL1)" = "$1"
	log_must zpool events -c
	log_must zpool replace -w $TESTPOOL1 ${F[3]} ${F[4]}
	log_must zpool wait -t scrub $TESTPOOL1
	log_must test "$(smr_resilver_type $TESTPOOL1)" = "$1"
	log_must zpool detach $TESTPOOL1 ${F[4]}
	log_must zpool labelclear -f ${F[3]}
	log_must zpool labelclear -f ${F[4]}
}

log_assert "drive-managed SMR vdevs resilver sequentially by default"
log_onexit cleanup

log_must truncate -s $MINVDEVSIZE ${F[1]} ${F[2]} ${F[3]} ${F[4]}
log_must zpool create -f $TESTPOOL1 mirror ${F[1]} ${F[2]}
log_must dd if=/dev/urandom of=/$TESTPOOL1/file bs=1M count=16
log_must zpool sync $TESTPOOL1

log_must set_tunable32 REBUILD_DRIVE_MANAGED 1
check healing

log_must zpool set smr=on $TESTPOOL1 ${F[2]}
check sequential

log_must set_tunable32 REBUILD_DRIVE_MANAGED 0
check healing

log_must set_tunable32 REBUILD_DRIVE_MANAGED 1
log_must zpool set smr=off $TESTPOOL1 ${F[2]}
check healing

log_must zpool events -c
log_must zpool attach -sw $TESTPOOL1 ${F[1]} ${F[3]}
log_must test "$(smr_resilver_type $TESTPOOL1)" = "sequential"

log_pass "drive-managed SMR vdevs resilver sequentially by default"
