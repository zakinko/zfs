dnl #
dnl # 5.19 API change
dnl # struct scsi_device caches the Block Device Characteristics VPD
dnl # page (B1h) as vpd_pgb1.
dnl #
AC_DEFUN([ZFS_AC_KERNEL_SRC_SCSI_VPD_PGB1], [
	ZFS_LINUX_TEST_SRC([scsi_vpd_pgb1], [
		#include <scsi/scsi_device.h>
	], [
		struct scsi_device *sdev __attribute__ ((unused)) = NULL;
		struct scsi_vpd *vpd __attribute__ ((unused));

		vpd = rcu_dereference(sdev->vpd_pgb1);
		(void) scsi_is_sdev_device(NULL);
	], [])
])

AC_DEFUN([ZFS_AC_KERNEL_SCSI_VPD_PGB1], [
	AC_MSG_CHECKING([whether scsi_device has vpd_pgb1])
	ZFS_LINUX_TEST_RESULT_SYMBOL([scsi_vpd_pgb1],
	    [scsi_is_sdev_device], [drivers/scsi/scsi_sysfs.c], [
		AC_MSG_RESULT(yes)
		AC_DEFINE(HAVE_SCSI_VPD_PGB1, 1,
		    [scsi_device has vpd_pgb1])
	],[
		AC_MSG_RESULT(no)
	])
])
