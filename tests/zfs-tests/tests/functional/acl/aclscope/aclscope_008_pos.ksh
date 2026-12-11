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
#	Under aclscope=directory the mode and the user flags of a directory
#	are changed by whoever holds delete_child, add_file or
#	add_subdirectory on its own ACL, as AFS lets the holder of delete or
#	insert store a directory's status, and not by write_attributes.
#

verify_runnable "both"

log_assert "aclscope=directory: a directory's status needs delete or insert"
log_onexit aclscope_cleanup

# chattr(1) on Linux opens the directory before its ioctl, so there the
# user also gets list_directory; it grants nothing about attributes.
if is_linux; then
	r=r
	nodump="chattr +d"
	dump="chattr -d"
else
	r=
	nodump="chflags nodump"
	dump="chflags dump"
fi

function dirace
{
	log_must chmod 0700 $d
	aclscope_reset $d
	aclscope_add $d $ZFS_ACL_STAFF1 $r$1 "" allow
}

aclscope_on
d=$TESTDIR/d2
log_must mkdir $d
# The Linux VFS refuses a chmod by anyone but the owner before asking
# the file system, unless the kernel has the NFSv4 ACL inode operations.
# Make staff1 the owner there: under aclscope=directory owning the
# directory gives no right of its own, so the ACL still decides.
if is_linux; then
	log_must chown $ZFS_ACL_STAFF1 $d
fi
dirace aAs
log_mustnot user_run $ZFS_ACL_STAFF1 chmod 0750 $d
log_mustnot user_run $ZFS_ACL_STAFF1 "$nodump $d"
dirace aDs
log_must user_run $ZFS_ACL_STAFF1 chmod 0750 $d
log_must user_run $ZFS_ACL_STAFF1 "$nodump $d"
log_must $dump $d
dirace aws
log_must user_run $ZFS_ACL_STAFF1 chmod 0755 $d
log_must user_run $ZFS_ACL_STAFF1 "$nodump $d"
dirace as
log_mustnot user_run $ZFS_ACL_STAFF1 chmod 0700 $d
log_must chmod 0700 $d

log_pass "aclscope=directory: a directory's status needs delete or insert"
