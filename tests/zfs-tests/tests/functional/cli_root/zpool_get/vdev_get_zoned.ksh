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
. $STF_SUITE/include/blkdev.shlib

#
# DESCRIPTION:
# The zoned vdev property shows the zoned model the device reports.
#
# STRATEGY:
# 1. A file vdev, and the mirror above it, show none.
# 2. On Linux, with a scsi_debug that takes zoned_cap= (stock scsi_debug
#    reports no ZONED value), a disk reporting drive managed in its Block
#    Device Characteristics VPD page shows drive-managed, and so does the
#    mirror holding it next to a file vdev, and the root.  Detaching it
#    and attaching it again moves the mirror and the root with it, and
#    the attach is a sequential rebuild though -s was not given.
# 3. A disk reporting host aware shows host-aware, and is rebuilt
#    sequentially the same way.
#

verify_runnable "global"

FILE1="$TEST_BASE_DIR/zoned-file1"
FILE2="$TEST_BASE_DIR/zoned-file2"

function zoned_of # pool vdev
{
	zpool get -Ho value zoned "$1" "$2"
}

function cleanup
{
	destroy_pool $TESTPOOL1
	rm -f $FILE1 $FILE2
	if is_linux && lsmod | grep -q scsi_debug; then
		unload_scsi_debug
	fi
}

log_assert "zoned vdev property reports the device's zoned model"
log_onexit cleanup

log_must truncate -s $MINVDEVSIZE $FILE1 $FILE2
log_must zpool create -f $TESTPOOL1 mirror $FILE1 $FILE2
log_must test "$(zoned_of $TESTPOOL1 $FILE1)" = "none"
log_must test "$(zoned_of $TESTPOOL1 mirror-0)" = "none"
log_must test "$(zoned_of $TESTPOOL1 root)" = "none"
destroy_pool $TESTPOOL1

is_linux || log_pass "zoned is none on file vdevs"
lsmod | grep -q scsi_debug && log_fail "scsi_debug module already installed"

# A stock scsi_debug loads with zoned_cap= ignored and has no such parameter.
modprobe scsi_debug dev_size_mb=256 zoned_cap=2 ||
	log_pass "zoned is none on file vdevs (no scsi_debug)"
if [[ "$(cat /sys/module/scsi_debug/parameters/zoned_cap 2>/dev/null)" != 2 ]]
then
	unload_scsi_debug
	log_pass "zoned is none on file vdevs (scsi_debug without zoned_cap)"
fi
block_device_wait
DISK=$(get_debug_device)
log_must test -n "$DISK"
log_must test "$(cat /sys/block/$DISK/device/scsi_disk/*/zoned_cap)" = \
    "drive-managed"

log_must zpool create -f $TESTPOOL1 mirror $DISK $FILE1
log_must test "$(zoned_of $TESTPOOL1 $FILE1)" = "none"
log_must test "$(zoned_of $TESTPOOL1 mirror-0)" = "drive-managed"
log_must test "$(zoned_of $TESTPOOL1 root)" = "drive-managed"
log_must zpool detach $TESTPOOL1 $DISK
log_must test "$(zoned_of $TESTPOOL1 root)" = "none"
log_must zpool events -c
log_must zpool attach -w $TESTPOOL1 $FILE1 $DISK
# Attaching a drive-managed disk rebuilds sequentially without -s.
log_must eval "zpool events -vH $TESTPOOL1 |
    grep -q 'resilver_type = \"sequential\"'"
log_must zpool wait -t scrub $TESTPOOL1
log_must test "$(zoned_of $TESTPOOL1 mirror-0)" = "drive-managed"
log_must test "$(zoned_of $TESTPOOL1 root)" = "drive-managed"
destroy_pool $TESTPOOL1
unload_scsi_debug

# A host-aware disk is handled as a drive-managed one.
log_must modprobe scsi_debug dev_size_mb=256 zoned_cap=1
block_device_wait
DISK=$(get_debug_device)
log_must test -n "$DISK"
log_must test "$(cat /sys/block/$DISK/device/scsi_disk/*/zoned_cap)" = \
    "host-aware"
log_must zpool create -f $TESTPOOL1 mirror $DISK $FILE1
log_must test "$(zoned_of $TESTPOOL1 $DISK)" = "host-aware"
log_must test "$(zoned_of $TESTPOOL1 mirror-0)" = "host-aware"
log_must zpool detach $TESTPOOL1 $DISK
log_must zpool events -c
log_must zpool attach -w $TESTPOOL1 $FILE1 $DISK
log_must eval "zpool events -vH $TESTPOOL1 |
    grep -q 'resilver_type = \"sequential\"'"
log_must zpool wait -t scrub $TESTPOOL1

log_pass "zoned vdev property reports the device's zoned model"
