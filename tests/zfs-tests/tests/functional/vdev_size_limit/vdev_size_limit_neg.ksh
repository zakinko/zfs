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
# devsize_limit is refused where it is not supported.
#
# STRATEGY:
# 1. A leaf of a mirror, a dRAID vdev, and a limit smaller than one
#    metaslab are refused.
# 2. A limit is refused while the pool has a checkpoint.
#

verify_runnable "global"

log_onexit vsl_cleanup

log_assert "devsize_limit is refused where it is not supported"

vsl_mkfiles $VSL_BIG a b c d
log_must zpool create -f $TESTPOOL mirror $VSL_DIR/a $VSL_DIR/b
typeset mss=$(vsl_ms_size $TESTPOOL)
log_mustnot zpool set devsize_limit=$VSL_BIG $TESTPOOL $VSL_DIR/a
log_mustnot zpool set devsize_limit=$((mss - 1)) $TESTPOOL mirror-0
log_must zpool checkpoint $TESTPOOL
log_mustnot zpool set devsize_limit=$((VSL_BIG / 2)) $TESTPOOL mirror-0
log_must zpool checkpoint -d -w $TESTPOOL
log_must destroy_pool $TESTPOOL

log_must zpool create -f $TESTPOOL draid1:2d:0s $VSL_DIR/a $VSL_DIR/b \
    $VSL_DIR/c
log_mustnot zpool set devsize_limit=$((VSL_BIG / 2)) $TESTPOOL \
    draid1:2d:3c:0s-0

log_pass "devsize_limit is refused where it is not supported"
