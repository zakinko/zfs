// SPDX-License-Identifier: CDDL-1.0
/*
 * This file and its contents are supplied under the terms of the
 * Common Development and Distribution License ("CDDL"), version 1.0.
 * You may only use this file in accordance with the terms of version
 * 1.0 of the CDDL.
 *
 * A full copy of the text of the CDDL should have accompanied this
 * source.  A copy of the CDDL is also available via the Internet at
 * https://opensource.org/license/CDDL-1.0.
 */

/*
 * Copyright (c) 2026 by Showta Ishizaki. All rights reserved.
 */

/*
 * Host-managed zoned devices.
 *
 * A sequential-write-required zone only accepts a write at its write
 * pointer, and only a zone reset moves the write pointer back.  The zone
 * layout and the write pointers come from the zone report that libzfs
 * attaches to each host-managed leaf in the config it hands in (create,
 * add, attach and import); the Linux functions that read it in the
 * kernel are exported to GPL modules only.  After that ZFS keeps track
 * of the write pointers itself.
 */

#include <sys/zfs_context.h>
#include <sys/spa.h>
#include <sys/vdev_impl.h>
#include <sys/vdev_zoned.h>
#include <sys/fs/zfs.h>

/*
 * Accept host-managed zoned devices.  Off by default while the support
 * is being tested; with it off they are refused as before.
 */
int zfs_zoned_enabled = 0;

void
vdev_zoned_parse(vdev_t *vd, nvlist_t *nv)
{
	uint64_t *rep, sectors;
	uint_t n;

	ASSERT(vd->vdev_ops->vdev_op_leaf);
	ASSERT0P(vd->vdev_zones);

	if (nvlist_lookup_uint64_array(nv, ZPOOL_CONFIG_ZONE_REPORT,
	    &rep, &n) != 0 || n == 0 ||
	    nvlist_lookup_uint64(nv, ZPOOL_CONFIG_ZONE_SECTORS,
	    &sectors) != 0 || !ISP2(sectors))
		return;

	vd->vdev_zone_shift = highbit64(sectors) - 1 + SPA_MINBLOCKSHIFT;
	vd->vdev_nzones = n;
	vd->vdev_zones = vmem_alloc(n * sizeof (vdev_zone_t), KM_SLEEP);
	for (uint_t i = 0; i < n; i++) {
		vdev_zone_t *vz = &vd->vdev_zones[i];

		vz->vz_type = ZONE_REPORT_TYPE(rep[i]);
		vz->vz_cond = ZONE_REPORT_COND(rep[i]);
		vz->vz_wp = ZONE_REPORT_WP(rep[i]) << SPA_MINBLOCKSHIFT;
	}
	(void) nvlist_lookup_uint64(nv, ZPOOL_CONFIG_ZONE_MAX_OPEN,
	    &vd->vdev_zone_max_open);
	(void) nvlist_lookup_uint64(nv, ZPOOL_CONFIG_ZONE_CAP_SHORT,
	    &vd->vdev_zone_cap_short);
}

/*
 * The import path rebuilds the vdev tree from the MOS config and copies
 * the paths over from the one userland passed in; the zone report has to
 * follow them.
 */
void
vdev_zoned_copy(vdev_t *svd, vdev_t *dvd)
{
	if (svd->vdev_zones == NULL)
		return;

	vdev_zoned_free(dvd);
	dvd->vdev_zone_shift = svd->vdev_zone_shift;
	dvd->vdev_nzones = svd->vdev_nzones;
	dvd->vdev_zones = vmem_alloc(dvd->vdev_nzones * sizeof (vdev_zone_t),
	    KM_SLEEP);
	memcpy(dvd->vdev_zones, svd->vdev_zones,
	    dvd->vdev_nzones * sizeof (vdev_zone_t));
	dvd->vdev_zone_max_open = svd->vdev_zone_max_open;
	dvd->vdev_zone_cap_short = svd->vdev_zone_cap_short;
}

void
vdev_zoned_free(vdev_t *vd)
{
	if (vd->vdev_zones != NULL) {
		vmem_free(vd->vdev_zones, vd->vdev_nzones *
		    sizeof (vdev_zone_t));
	}
	vd->vdev_zones = NULL;
	vd->vdev_nzones = 0;
	vd->vdev_zone_shift = 0;
	vd->vdev_zone_max_open = 0;
	vd->vdev_zone_cap_short = 0;
}

static int
vdev_zoned_refuse(vdev_t *vd, vdev_aux_t aux, int error, const char *why)
{
	vd->vdev_stat.vs_aux = aux;
	vdev_dbgmsg(vd, "zoned: %s", why);
	return (SET_ERROR(error));
}

/*
 * Called by the platform open of a leaf that the device reports as
 * host-managed, with the zone size and capacity in bytes that the device
 * itself gives.  Check the report against them and against what the
 * pool layout needs.
 */
int
vdev_zoned_open(vdev_t *vd, uint64_t zone_size, uint64_t psize)
{
	uint64_t nconv = 0;

	if (!zfs_zoned_enabled) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_DISABLED,
		    ENOTSUP, "host-managed zoned device is not supported "
		    "while zfs_zoned_enabled is 0"));
	}
	if (vd->vdev_zones == NULL) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_NO_REPORT,
		    ENOTSUP, "opened without a zone report"));
	}
	if (!ISP2(zone_size) || zone_size != 1ULL << vd->vdev_zone_shift ||
	    vd->vdev_nzones != howmany(psize, zone_size)) {
		vdev_dbgmsg(vd, "zoned: device has %llu zones of %llu bytes",
		    (u_longlong_t)howmany(psize, zone_size),
		    (u_longlong_t)zone_size);
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_NO_REPORT,
		    EINVAL, "zone report does not match the device"));
	}
	if (vd->vdev_zone_cap_short != 0) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CAPACITY,
		    ENOTSUP, "zone capacity is below the zone size"));
	}
	if (vd->vdev_zones[0].vz_type != ZONE_TYPE_CONVENTIONAL) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_NO_CONV,
		    ENOTSUP, "zone 0 is not conventional, no place for "
		    "the labels"));
	}

	for (uint64_t z = 0; z < vd->vdev_nzones; z++) {
		if (vd->vdev_zones[z].vz_type == ZONE_TYPE_CONVENTIONAL)
			nconv++;
	}
	vdev_dbgmsg(vd, "zoned: %llu zones of %lluM, %llu conventional, "
	    "max open %llu", (u_longlong_t)vd->vdev_nzones,
	    (u_longlong_t)(zone_size >> 20), (u_longlong_t)nconv,
	    (u_longlong_t)vd->vdev_zone_max_open);

	return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CONFIG, ENOTSUP,
	    "allocation on zoned devices is not implemented"));
}

ZFS_MODULE_PARAM(zfs, zfs_, zoned_enabled, INT, ZMOD_RW,
	"Accept host-managed zoned devices");
