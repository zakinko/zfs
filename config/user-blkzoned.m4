dnl # SPDX-License-Identifier: CDDL-1.0
dnl #
dnl # Check for the zoned block device ioctls (BLKREPORTZONE), and for the
dnl # zone capacity field that Linux 5.9 added to struct blk_zone.
dnl #
AC_DEFUN([ZFS_AC_CONFIG_USER_BLKZONED], [
	AC_CHECK_HEADERS([linux/blkzoned.h], [
		AC_CHECK_MEMBER([struct blk_zone.capacity], [
			AC_DEFINE([HAVE_BLK_ZONE_CAPACITY], [1],
			    [struct blk_zone has a capacity field])
		], [], [[#include <linux/blkzoned.h>]])
	])
])
