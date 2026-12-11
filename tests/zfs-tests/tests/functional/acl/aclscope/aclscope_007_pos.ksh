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
#	Under aclscope=directory the user flags of a file are changed by
#	whoever may change its other attributes (write_attributes, from
#	the directory), as AFS lets the holder of the write right store a
#	file's status, and not by its owner as such.
#

verify_runnable "both"

log_assert "aclscope=directory: chflags needs write_attributes, not ownership"
log_onexit aclscope_cleanup

aclscope_on
d=$TESTDIR/d
f=$d/f

# chattr(1) on Linux opens the file before its ioctl, so there each
# user also gets read_data; it grants nothing about attributes.
if is_linux; then
	r=r
	nodump="chattr +d"
	dump="chattr -d"
else
	r=
	nodump="chflags nodump"
	dump="chflags dump"
fi

function hasnodump
{
	if is_linux; then
		lsattr -d $1 | awk '{print $1}' | grep -q d
	else
		ls -lo $1 | grep -q nodump
	fi
}

log_must mkdir $d
aclscope_dir $d $ZFS_ACL_STAFF1 $DIRRW $FILERW $ZFS_ACL_STAFF2 x s
log_must user_run $ZFS_ACL_STAFF1 "echo hello > $f"
log_must user_run $ZFS_ACL_STAFF1 "$nodump $f"
log_must user_run $ZFS_ACL_STAFF1 "$dump $f"

aclscope_dir $d $ZFS_ACL_STAFF1 $DIRRW ${r}s $ZFS_ACL_STAFF2 x ${r}aAs
log_mustnot user_run $ZFS_ACL_STAFF1 "$nodump $f"
log_must user_run $ZFS_ACL_STAFF2 "$nodump $f"
log_must hasnodump $f

aclscope_dir $d $ZFS_ACL_STAFF1 $DIRRW ${r}s $ZFS_ACL_STAFF2 x ${r}s
log_mustnot user_run $ZFS_ACL_STAFF2 "$dump $f"
log_must $dump $f

log_pass "aclscope=directory: chflags needs write_attributes, not ownership"
