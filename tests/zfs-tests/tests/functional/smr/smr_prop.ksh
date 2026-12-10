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
# The smr vdev property takes auto, on and off on a leaf vdev, keeps its
# value across export and import, and is refused on interior vdevs.
#

verify_runnable "global"

FILE1="$TEST_BASE_DIR/smr-file1"
FILE2="$TEST_BASE_DIR/smr-file2"

function cleanup
{
	destroy_pool $TESTPOOL1
	rm -f $FILE1 $FILE2
}

log_assert "smr vdev property can be set on leaf vdevs only"
log_onexit cleanup

log_must truncate -s $MINVDEVSIZE $FILE1 $FILE2
log_must zpool create -f $TESTPOOL1 mirror $FILE1 $FILE2
log_must test "$(get_vdev_prop smr $TESTPOOL1 $FILE1)" = "auto"
for v in on off auto on; do
	log_must zpool set smr=$v $TESTPOOL1 $FILE1
	log_must test "$(get_vdev_prop smr $TESTPOOL1 $FILE1)" = "$v"
done
log_mustnot zpool set smr=on $TESTPOOL1 mirror-0
log_mustnot zpool set smr=on $TESTPOOL1 root
log_mustnot zpool set smr=bogus $TESTPOOL1 $FILE1

log_must zpool export $TESTPOOL1
log_must zpool import -d $TEST_BASE_DIR $TESTPOOL1
log_must test "$(get_vdev_prop smr $TESTPOOL1 $FILE1)" = "on"
log_must test "$(get_vdev_prop smr $TESTPOOL1 $FILE2)" = "auto"

log_pass "smr vdev property can be set on leaf vdevs only"
