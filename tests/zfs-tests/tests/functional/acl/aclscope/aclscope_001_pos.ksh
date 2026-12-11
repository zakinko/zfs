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
# Copyright (c) 2026 by Showta Ishizaki
#

. $STF_SUITE/tests/functional/acl/aclscope/aclscope.kshlib

#
# DESCRIPTION:
#	Under aclscope=directory chmod(2) succeeds and changes the mode,
#	leaves every ACL alone, and the mode takes no part in access.
#
# STRATEGY:
#	1. Give staff1 read and write in a directory, staff2 only search.
#	2. As staff1 create a file and chmod it 000.
#	3. Verify the mode is 000, staff1 still reads and writes it, and
#	   the ACL the file shows is unchanged.
#	4. As root chmod it 0777 and verify staff2 still cannot read it.
#

verify_runnable "both"

log_assert "aclscope=directory: chmod changes the mode and not access"
log_onexit aclscope_cleanup

aclscope_on
d=$TESTDIR/d
f=$d/f
log_must mkdir $d
aclscope_dir $d $ZFS_ACL_STAFF1 $DIRRW $FILERW $ZFS_ACL_STAFF2 x s

log_must user_run $ZFS_ACL_STAFF1 "echo hello > $f"
before=$(aclscope_getacl $f)
log_must user_run $ZFS_ACL_STAFF1 chmod 000 $f
log_must test "$(aclscope_mode $f)" = "0"
log_must user_run $ZFS_ACL_STAFF1 cat $f
log_must user_run $ZFS_ACL_STAFF1 "echo again >> $f"
after=$(aclscope_getacl $f)
log_must test "$before" = "$after"

log_must chmod 0777 $f
log_mustnot user_run $ZFS_ACL_STAFF2 cat $f
log_mustnot user_run $ZFS_ACL_STAFF2 "echo no >> $f"

log_pass "aclscope=directory: chmod changes the mode and not access"
