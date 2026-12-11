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
. $STF_SUITE/tests/functional/vdev_size_limit/vdev_size_limit.kshlib

#
# DESCRIPTION:
# A vdev does not grow past its devsize_limit through autoexpand or
# "zpool online -e", and grows again once the limit is removed.
#
# STRATEGY:
# 1. Create a pool on one 1G file, with autoexpand on.
# 2. Set devsize_limit to the current size and grow the file to 2G.
# 3. Online -e, export and import: the size must stay.
# 4. Set devsize_limit to 0 and online -e: the vdev must grow.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit holds against autoexpand"

vsl_mkfiles $((VSL_BIG / 2)) a
log_must zpool create -f -o autoexpand=on $TESTPOOL $VSL_DIR/a
typeset vdev=$VSL_DIR/a
typeset size=$(vsl_size $TESTPOOL $vdev)

log_must zpool set devsize_limit="$(vsl_devsize $size 1)" $TESTPOOL $vdev
log_must truncate -s $VSL_BIG $VSL_DIR/a
log_must zpool online -e $TESTPOOL $vdev
log_must zpool sync $TESTPOOL
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$size"
log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must zpool online -e $TESTPOOL $vdev
log_must test "$(vsl_size $TESTPOOL $vdev)" = "$size"

log_must zpool set devsize_limit=0 $TESTPOOL $vdev
log_must zpool online -e $TESTPOOL $vdev
log_must zpool sync $TESTPOOL
log_must test "$(vsl_size $TESTPOOL $vdev)" -gt "$size"
log_must zdb -mm $TESTPOOL

log_pass "devsize_limit holds against autoexpand"
