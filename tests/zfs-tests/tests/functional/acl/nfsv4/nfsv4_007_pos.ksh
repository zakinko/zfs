#!/bin/ksh -p
# SPDX-License-Identifier: CDDL-1.0
#
# This file and its contents are supplied under the terms of the
# Common Development and Distribution License ("CDDL"), version 1.0.
# You may only use this file in accordance with the terms of version
# 1.0 of the CDDL.
#
# A full copy of the CDDL should have accompanied this
# source.  A copy of the CDDL is also available via the Internet at
# https://opensource.org/license/CDDL-1.0.
#

. $STF_SUITE/include/libtest.shlib
. $STF_SUITE/tests/functional/acl/acl_common.kshlib

#
# DESCRIPTION:
#	The ACL a chmod makes, read and written back, and an empty ACL, which
#	is no ACL and the access of the mode (draft-ietf-nfsv4-acls-update-06
#	5.2), leave each of the 512 rwx modes as it was.  Computed by 10.5,
#	the modes where the others may do what the group may not (0604) lost
#	the others' bits.
#

verify_runnable "global"

typeset f=$TESTDIR/file.7

function cleanup
{
	rm -f $f
}

function mode
{
	printf '%03o' $((8#$(stat -c %a $f)))
}

log_assert "The ACL a chmod makes, and an empty ACL, keep the mode"
log_onexit cleanup

log_must touch $f
typeset -i m bad=0
typeset o acl
for ((m = 0; m < 512; m++)); do
	o=$(printf '%03o' $m)
	chmod $o $f || log_fail "chmod $o"
	acl=$(getfattr --absolute-names -e hex -n system.nfs4_acl $f | \
	    sed -n 's/^system.nfs4_acl=//p')
	setfattr -n system.nfs4_acl -v $acl $f || log_fail "write back at $o"
	if [[ $(mode) != $o ]]; then
		log_note "$o, the ACL written back: $(mode)"
		((bad++))
	fi
	chmod $o $f
	# The count of system.nfs4_acl, no ACE after it.
	setfattr -n system.nfs4_acl -v 0x00000000 $f || log_fail "empty at $o"
	if [[ $(mode) != $o ]]; then
		log_note "$o, an empty ACL: $(mode)"
		((bad++))
	fi
done
((bad == 0)) || log_fail "$bad modes changed"

log_pass "The ACL a chmod makes, and an empty ACL, keep the mode"
