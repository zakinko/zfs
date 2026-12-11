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
#include <sys/spa_impl.h>
#include <sys/vdev_impl.h>
#include <sys/vdev_zoned.h>
#include <sys/metaslab_impl.h>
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
 * The layout of a zoned top-level vdev, from its config: the zone size,
 * which fixes where DVA 0 is and the metaslab size, and the runs of
 * conventional zones, which hold everything but file and zvol data.
 * Both stay valid when the disks are read through something that is not
 * zoned, such as an image copied to an ordinary file.
 */
void
vdev_zoned_parse_top(vdev_t *vd, nvlist_t *nv)
{
	uint64_t shift, *conv;
	uint_t n;

	if (nvlist_lookup_uint64(nv, ZPOOL_CONFIG_ZONE_SHIFT, &shift) != 0)
		return;
	vd->vdev_zone_shift = shift;
	if (nvlist_lookup_uint64_array(nv, ZPOOL_CONFIG_ZONE_CONV,
	    &conv, &n) == 0 && n != 0 && n % 2 == 0) {
		vd->vdev_zone_conv = kmem_alloc(n * sizeof (uint64_t),
		    KM_SLEEP);
		memcpy(vd->vdev_zone_conv, conv, n * sizeof (uint64_t));
		vd->vdev_zone_nconv = n;
	}
}

void
vdev_zoned_config_generate(vdev_t *vd, nvlist_t *nv)
{
	if (vd != vd->vdev_top || vd->vdev_zone_shift == 0 ||
	    vd->vdev_zone_conv == NULL)
		return;
	fnvlist_add_uint64(nv, ZPOOL_CONFIG_ZONE_SHIFT, vd->vdev_zone_shift);
	fnvlist_add_uint64_array(nv, ZPOOL_CONFIG_ZONE_CONV,
	    vd->vdev_zone_conv, vd->vdev_zone_nconv);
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
	if (vd->vdev_zone_conv != NULL) {
		kmem_free(vd->vdev_zone_conv, vd->vdev_zone_nconv *
		    sizeof (uint64_t));
	}
	vd->vdev_zones = NULL;
	vd->vdev_nzones = 0;
	vd->vdev_zone_shift = 0;
	vd->vdev_zone_max_open = 0;
	vd->vdev_zone_cap_short = 0;
	vd->vdev_zone_conv = NULL;
	vd->vdev_zone_nconv = 0;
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
	/* A metaslab is one zone and must hold the largest block. */
	if (zone_size < SPA_MAXBLOCKSIZE) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CONFIG,
		    ENOTSUP, "zones are smaller than the largest block"));
	}

	/*
	 * Only single disks and mirrors of zoned disks are supported, and
	 * only for the normal class: spares, cache, log, special and dedup
	 * devices are written in ways a sequential zone cannot take.
	 */
	vdev_t *pvd = vd->vdev_parent;
	if (vd->vdev_aux != NULL) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CONFIG,
		    ENOTSUP, "cannot be a spare or cache device"));
	}
	if (pvd != NULL && pvd->vdev_parent != NULL &&
	    pvd->vdev_ops != &vdev_mirror_ops) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CONFIG,
		    ENOTSUP, "only single disks and mirrors are supported"));
	}
	if (vd->vdev_top != NULL && (vd->vdev_top->vdev_islog ||
	    vd->vdev_top->vdev_alloc_bias != VDEV_BIAS_NONE)) {
		return (vdev_zoned_refuse(vd, VDEV_AUX_ZONED_CONFIG,
		    ENOTSUP, "cannot be a log, special or dedup device"));
	}

	for (uint64_t z = 0; z < vd->vdev_nzones; z++) {
		if (vd->vdev_zones[z].vz_type == ZONE_TYPE_CONVENTIONAL)
			nconv++;
	}
	vdev_dbgmsg(vd, "zoned: %llu zones of %lluM, %llu conventional, "
	    "max open %llu", (u_longlong_t)vd->vdev_nzones,
	    (u_longlong_t)(zone_size >> 20), (u_longlong_t)nconv,
	    (u_longlong_t)vd->vdev_zone_max_open);

	return (0);
}

static void
vdev_zoned_conv_runs(vdev_t *lvd, uint64_t **runsp, uint_t *np)
{
	uint64_t *runs = NULL;
	uint_t n = 0;

	for (uint64_t z = 0; z < lvd->vdev_nzones; z++) {
		if (lvd->vdev_zones[z].vz_type != ZONE_TYPE_CONVENTIONAL)
			continue;
		if (n != 0 && runs[n - 2] + runs[n - 1] == z) {
			runs[n - 1]++;
			continue;
		}
		uint64_t *nruns = kmem_alloc((n + 2) * sizeof (uint64_t),
		    KM_SLEEP);
		if (n != 0) {
			memcpy(nruns, runs, n * sizeof (uint64_t));
			kmem_free(runs, n * sizeof (uint64_t));
		}
		runs = nruns;
		runs[n++] = z;
		runs[n++] = 1;
	}
	*runsp = runs;
	*np = n;
}

static boolean_t
vdev_zoned_same_layout(vdev_t *a, vdev_t *b)
{
	if (a->vdev_zone_shift != b->vdev_zone_shift ||
	    a->vdev_nzones != b->vdev_nzones)
		return (B_FALSE);
	for (uint64_t z = 0; z < a->vdev_nzones; z++) {
		if (a->vdev_zones[z].vz_type != b->vdev_zones[z].vz_type)
			return (B_FALSE);
	}
	return (B_TRUE);
}

/*
 * Called once a top-level vdev's children are open.  All leaves under a
 * zoned top-level vdev must be zoned the same way; take the layout from
 * them on first use, and check it against the config after that.
 */
int
vdev_zoned_open_top(vdev_t *tvd)
{
	vdev_t *first = NULL;
	boolean_t plain = B_FALSE;
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;

	ASSERT3P(tvd, ==, tvd->vdev_top);

	for (uint64_t c = 0; c < nleaves; c++) {
		vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
		    tvd->vdev_child[c];

		if (!lvd->vdev_ops->vdev_op_leaf || lvd->vdev_zones == NULL) {
			plain = B_TRUE;
			continue;
		}
		if (first == NULL) {
			first = lvd;
		} else if (!vdev_zoned_same_layout(first, lvd)) {
			return (vdev_zoned_refuse(tvd, VDEV_AUX_ZONED_CONFIG,
			    ENOTSUP, "mirror of differently zoned devices"));
		}
	}

	if (first == NULL)
		return (0);

	if (plain && tvd->vdev_zone_conv == NULL) {
		/* A new top-level vdev that mixes zoned and plain disks. */
		return (vdev_zoned_refuse(tvd, VDEV_AUX_ZONED_CONFIG,
		    ENOTSUP, "mirror of zoned and ordinary devices"));
	}

	uint64_t *runs;
	uint_t n;
	vdev_zoned_conv_runs(first, &runs, &n);

	if (tvd->vdev_zone_conv == NULL) {
		tvd->vdev_zone_shift = first->vdev_zone_shift;
		tvd->vdev_zone_conv = runs;
		tvd->vdev_zone_nconv = n;
		return (0);
	}

	boolean_t same = (tvd->vdev_zone_shift == first->vdev_zone_shift &&
	    tvd->vdev_zone_nconv == n &&
	    memcmp(tvd->vdev_zone_conv, runs, n * sizeof (uint64_t)) == 0);
	if (n != 0)
		kmem_free(runs, n * sizeof (uint64_t));
	if (!same) {
		return (vdev_zoned_refuse(tvd, VDEV_AUX_ZONED_CONFIG,
		    EINVAL, "zone layout differs from the pool config"));
	}
	return (0);
}

/*
 * True if metaslab msid of a zoned top-level vdev lies in a sequential
 * zone.  Metaslabs are zones, counted from the first zone past the
 * labels.
 */
boolean_t
vdev_zoned_ms_seq(vdev_t *tvd, uint64_t msid)
{
	if (tvd->vdev_zone_shift == 0)
		return (B_FALSE);

	uint64_t shift = tvd->vdev_zone_shift;
	uint64_t z = msid +
	    (MAX(VDEV_LABEL_START_SIZE, 1ULL << shift) >> shift);

	for (uint_t i = 0; i < tvd->vdev_zone_nconv; i += 2) {
		if (z >= tvd->vdev_zone_conv[i] &&
		    z < tvd->vdev_zone_conv[i] + tvd->vdev_zone_conv[i + 1])
			return (B_FALSE);
	}
	return (B_TRUE);
}

/* The number of zoned top-level vdevs under rvd. */
uint64_t
vdev_zoned_count(vdev_t *rvd)
{
	uint64_t n = 0;

	for (uint64_t c = 0; c < rvd->vdev_children; c++) {
		if (rvd->vdev_child[c]->vdev_zone_shift != 0)
			n++;
	}
	return (n);
}

ZFS_MODULE_PARAM(zfs, zfs_, zoned_enabled, INT, ZMOD_RW,
	"Accept host-managed zoned devices");
