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
#include <sys/zio.h>
#include <sys/abd.h>
#include <sys/zap.h>
#include <sys/dmu.h>
#include <sys/dmu_tx.h>
#include <sys/dsl_pool.h>
#include <sys/dsl_synctask.h>
#include <sys/txg.h>
#include <sys/fs/zfs.h>

/*
 * Writes to the sequential zones of a host-managed leaf have to reach the
 * device in write pointer order.  The allocator hands out space in that
 * order (metaslab_zoned_alloc()), but the zios get to the leaf in whatever
 * order the pipeline finishes them.  Each leaf therefore keeps, per zone,
 * the offset where the next write must go, holds a write that arrives
 * early until the ones before it have been issued, and issues them in
 * order under one lock, bypassing the vdev queue, which would sort them
 * again.  Linux 6.10 and later plug zone writes in the block layer, but
 * only keep the order they were submitted in.
 *
 * A write that fails, or that cannot be issued, leaves the device's write
 * pointer behind ours; nothing more can be written to that zone of that
 * leaf, so the zone is marked broken there and later writes to it fail at
 * once (the other side of a mirror still has them).
 */
typedef struct vdev_zone_wait {
	avl_node_t	vzw_node;
	uint64_t	vzw_offset;
	zio_t		*vzw_zio;
} vdev_zone_wait_t;

typedef struct vdev_zone_gate {
	kmutex_t	vzg_lock;
	avl_tree_t	vzg_pending;	/* early writes, by offset */
	uint64_t	vzg_nzones;
	uint64_t	*vzg_next;	/* offset of the next write, per zone */
	uint8_t		*vzg_broken;	/* zone lost a write, per zone */
	uint64_t	*vzg_fill;	/* zero up to here first, per zone */
	uint32_t	*vzg_inflight;	/* issued, not done, per zone */
} vdev_zone_gate_t;

/*
 * Most zones a vdev writes to at once.  The device's own limit, when it
 * has one, is lower still.
 */
static uint_t zfs_zoned_max_open = 16;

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

static int
vdev_zone_wait_compare(const void *a, const void *b)
{
	const vdev_zone_wait_t *wa = a, *wb = b;

	return (TREE_CMP(wa->vzw_offset, wb->vzw_offset));
}

/*
 * A sequential zone in any other condition (READ ONLY, OFFLINE,
 * INACTIVE) has no valid write pointer (ZBC-3 r06 5.8.2 table 45) and
 * refuses writes and resets with DATA PROTECT (5.1.2).
 */
static boolean_t
vdev_zone_usable(const vdev_zone_t *vz)
{
	switch (vz->vz_cond) {
	case ZONE_COND_NOT_WP:
	case ZONE_COND_EMPTY:
	case ZONE_COND_IMP_OPEN:
	case ZONE_COND_EXP_OPEN:
	case ZONE_COND_CLOSED:
	case ZONE_COND_FULL:
		return (B_TRUE);
	default:
		return (vz->vz_type == ZONE_TYPE_CONVENTIONAL);
	}
}

static void
vdev_zoned_gate_create(vdev_t *vd)
{
	vdev_zone_gate_t *g = kmem_zalloc(sizeof (*g), KM_SLEEP);

	mutex_init(&g->vzg_lock, NULL, MUTEX_DEFAULT, NULL);
	avl_create(&g->vzg_pending, vdev_zone_wait_compare,
	    sizeof (vdev_zone_wait_t), offsetof(vdev_zone_wait_t, vzw_node));
	g->vzg_nzones = vd->vdev_nzones;
	g->vzg_next = vmem_zalloc(g->vzg_nzones * sizeof (uint64_t), KM_SLEEP);
	g->vzg_broken = vmem_zalloc(g->vzg_nzones, KM_SLEEP);
	g->vzg_fill = vmem_zalloc(g->vzg_nzones * sizeof (uint64_t), KM_SLEEP);
	g->vzg_inflight = vmem_zalloc(g->vzg_nzones * sizeof (uint32_t),
	    KM_SLEEP);
	for (uint64_t z = 0; z < g->vzg_nzones; z++) {
		/* Taken as full and broken, so it is never written. */
		if (!vdev_zone_usable(&vd->vdev_zones[z])) {
			g->vzg_next[z] = (z + 1) << vd->vdev_zone_shift;
			g->vzg_broken[z] = 1;
			continue;
		}
		g->vzg_next[z] = (z << vd->vdev_zone_shift) +
		    vd->vdev_zones[z].vz_wp;
	}
	vd->vdev_zgate = g;
}

static void
vdev_zoned_gate_destroy(vdev_t *vd)
{
	vdev_zone_gate_t *g = vd->vdev_zgate;

	if (g == NULL)
		return;
	ASSERT0(avl_numnodes(&g->vzg_pending));
	avl_destroy(&g->vzg_pending);
	vmem_free(g->vzg_next, g->vzg_nzones * sizeof (uint64_t));
	vmem_free(g->vzg_broken, g->vzg_nzones);
	vmem_free(g->vzg_fill, g->vzg_nzones * sizeof (uint64_t));
	vmem_free(g->vzg_inflight, g->vzg_nzones * sizeof (uint32_t));
	mutex_destroy(&g->vzg_lock);
	kmem_free(g, sizeof (*g));
	vd->vdev_zgate = NULL;
}

void
vdev_zoned_free(vdev_t *vd)
{
	vdev_zoned_gate_destroy(vd);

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

	/* Reopening keeps the write pointers ZFS has been tracking. */
	if (vd->vdev_zgate == NULL)
		vdev_zoned_gate_create(vd);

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

	uint64_t z = vdev_zoned_phys_zone(tvd, msid);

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

/*
 * The write pointer of metaslab msid of a zoned top-level vdev, as an
 * offset into it: the furthest of its leaves' reports.
 *
 * After a crash the device's write pointers are where the writes that
 * reached it left them, which can be past what the space maps of the
 * last synced txg allocated; that space is not allocated, and is not
 * allocatable either until the zone is reset.  The sides of a mirror can
 * also have got different distances.  A side that is behind is filled
 * with zeros up to the furthest one, so that both take the next write
 * at the same offset; whatever it missed there that was still needed is
 * found by checksum and read from the other side.
 */
uint64_t
vdev_zoned_ms_wp(vdev_t *tvd, uint64_t msid)
{
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;
	uint64_t wp = 0;

	/* A retired metaslab whose zone was given to another has none. */
	if (vdev_zoned_phys_zone(tvd, msid) == (UINT64_MAX >> 1))
		return (0);

	for (int pass = 0; pass < 2; pass++) {
		for (uint64_t c = 0; c < nleaves; c++) {
			vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
			    tvd->vdev_child[c];
			vdev_zone_gate_t *g = lvd->vdev_zgate;

			if (g == NULL)
				continue;
			uint64_t start = vdev_label_start_size(lvd) +
			    vdev_zoned_xlate(lvd, msid << tvd->vdev_ms_shift);
			uint64_t z = start >> lvd->vdev_zone_shift;
			if (z >= g->vzg_nzones)
				continue;
			mutex_enter(&g->vzg_lock);
			uint64_t lwp = g->vzg_next[z] - start;
			boolean_t behind = (pass == 1 && lwp < wp &&
			    !g->vzg_broken[z]);
			if (pass == 0)
				wp = MAX(wp, lwp);
			mutex_exit(&g->vzg_lock);
			if (!behind)
				continue;
			vdev_dbgmsg(lvd, "zoned: zone %llu is behind (%llu < "
			    "%llu)", (u_longlong_t)z, (u_longlong_t)lwp,
			    (u_longlong_t)wp);
			/* Filled before the next write (vdev_zoned_io_start) */
			mutex_enter(&g->vzg_lock);
			g->vzg_fill[z] = start + wp;
			mutex_exit(&g->vzg_lock);
		}
	}
	return (wp);
}

/*
 * True if the zone under the metaslab cannot be written or reset on some
 * leaf (vdev_zone_usable()); its metaslab is left as it is.
 */
boolean_t
vdev_zoned_ms_dead(vdev_t *tvd, uint64_t msid)
{
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;

	if (vdev_zoned_phys_zone(tvd, msid) == (UINT64_MAX >> 1))
		return (B_FALSE);
	for (uint64_t c = 0; c < nleaves; c++) {
		vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
		    tvd->vdev_child[c];

		if (lvd->vdev_zgate == NULL || lvd->vdev_zones == NULL)
			continue;
		uint64_t z = (vdev_label_start_size(lvd) +
		    vdev_zoned_xlate(lvd, msid << tvd->vdev_ms_shift)) >>
		    lvd->vdev_zone_shift;
		if (z < lvd->vdev_nzones &&
		    !vdev_zone_usable(&lvd->vdev_zones[z]))
			return (B_TRUE);
	}
	return (B_FALSE);
}

/*
 * The most sequential zones of a top-level vdev to have partly written at
 * once.
 */
uint64_t
vdev_zoned_max_open(vdev_t *tvd)
{
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;
	uint64_t max = zfs_zoned_max_open;

	for (uint64_t c = 0; c < nleaves; c++) {
		vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
		    tvd->vdev_child[c];
		if (lvd->vdev_zone_max_open != 0)
			max = MIN(max, lvd->vdev_zone_max_open);
	}
	return (MAX(max, 1));
}

static void
vdev_zoned_fill_done(zio_t *zio)
{
	abd_free(zio->io_abd);
}

/*
 * Write zeros at a physical offset of a zoned leaf, in pieces no larger
 * than the shared zero buffer (abd_get_zeros()).
 */
static void
vdev_zoned_fill_leaf(vdev_t *lvd, uint64_t offset, uint64_t size)
{
	while (size != 0) {
		uint64_t n = MIN(size, SPA_MAXBLOCKSIZE);

		zio_nowait(zio_write_phys(NULL, lvd, offset, n,
		    abd_get_zeros(n), ZIO_CHECKSUM_OFF, vdev_zoned_fill_done,
		    NULL, ZIO_PRIORITY_ASYNC_WRITE,
		    ZIO_FLAG_CANFAIL | ZIO_FLAG_PHYSICAL, B_FALSE));
		offset += n;
		size -= n;
	}
}

/*
 * Space was allocated in a sequential zone and will not be written: the
 * writes after it would wait for it for ever.  Write zeros there instead.
 */
void
vdev_zoned_fill(vdev_t *tvd, uint64_t offset, uint64_t size)
{
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;

	for (uint64_t c = 0; c < nleaves; c++) {
		vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
		    tvd->vdev_child[c];

		if (lvd->vdev_zgate == NULL)
			continue;
		vdev_zoned_fill_leaf(lvd, vdev_zoned_xlate(lvd, offset) +
		    vdev_label_start_size(lvd), size);
	}
}

/* Fail every write waiting for zone z.  Called with vzg_lock held. */
static void
vdev_zoned_break(vdev_t *vd, uint64_t z)
{
	vdev_zone_gate_t *g = vd->vdev_zgate;
	uint64_t start = z << vd->vdev_zone_shift;
	uint64_t end = start + (1ULL << vd->vdev_zone_shift);
	vdev_zone_wait_t key = { .vzw_offset = start }, *w;
	avl_index_t where;

	ASSERT(MUTEX_HELD(&g->vzg_lock));

	if (!g->vzg_broken[z])
		vdev_dbgmsg(vd, "zoned: zone %llu lost a write",
		    (u_longlong_t)z);
	g->vzg_broken[z] = 1;

	if ((w = avl_find(&g->vzg_pending, &key, &where)) == NULL)
		w = avl_nearest(&g->vzg_pending, where, AVL_AFTER);
	while (w != NULL && w->vzw_offset < end) {
		vdev_zone_wait_t *next = AVL_NEXT(&g->vzg_pending, w);
		zio_t *zio = w->vzw_zio;

		avl_remove(&g->vzg_pending, w);
		kmem_free(w, sizeof (*w));
		zio->io_error = SET_ERROR(EIO);
		zio_interrupt(zio);
		w = next;
	}
}

/*
 * Called from zio_vdev_io_start() for every leaf write.  Returns B_FALSE
 * if the write is not to a sequential zone and should take the usual
 * path; otherwise it has been issued, held or failed here.
 */
boolean_t
vdev_zoned_io_start(zio_t *zio)
{
	vdev_t *vd = zio->io_vd;
	vdev_zone_gate_t *g = vd->vdev_zgate;

	if (g == NULL || zio->io_type != ZIO_TYPE_WRITE)
		return (B_FALSE);

	uint64_t z = zio->io_offset >> vd->vdev_zone_shift;
	if (z >= g->vzg_nzones ||
	    vd->vdev_zones[z].vz_type == ZONE_TYPE_CONVENTIONAL)
		return (B_FALSE);

	zio->io_flags |= ZIO_FLAG_DONT_QUEUE;
	zio->io_queue_state = ZIO_QS_NONE;
	zio->io_timestamp = gethrtime();

	vdev_zone_wait_t *w = kmem_alloc(sizeof (*w), KM_SLEEP);
	w->vzw_offset = zio->io_offset;
	w->vzw_zio = zio;

	mutex_enter(&g->vzg_lock);
	if (g->vzg_broken[z] || !vdev_accessible(vd, zio) ||
	    zio->io_offset < g->vzg_next[z]) {
		/*
		 * Below the write pointer is a rewrite, which a sequential
		 * zone cannot take: a repair, or a retry of a failed write.
		 */
		if (zio->io_offset >= g->vzg_next[z])
			vdev_zoned_break(vd, z);
		mutex_exit(&g->vzg_lock);
		kmem_free(w, sizeof (*w));
		zio->io_error = SET_ERROR(EIO);
		zio_interrupt(zio);
		return (B_TRUE);
	}
	if (zio->io_offset != g->vzg_next[z]) {
		/*
		 * This side was behind the other after import
		 * (vdev_zoned_ms_wp()): zero the gap first, once.
		 */
		uint64_t from = g->vzg_next[z], to = g->vzg_fill[z];
		if (to <= from || zio->io_offset < to)
			to = 0;
		else
			g->vzg_fill[z] = 0;
		avl_add(&g->vzg_pending, w);
		mutex_exit(&g->vzg_lock);
		if (to != 0)
			vdev_zoned_fill_leaf(vd, from, to - from);
		return (B_TRUE);
	}

	/* Issue this write and every held one that now follows on. */
	kmem_free(w, sizeof (*w));
	while (zio != NULL) {
		vdev_zone_wait_t key;

		g->vzg_next[z] = zio->io_offset + zio->io_size;
		g->vzg_inflight[z]++;
		zio->io_delay = gethrtime();
		vd->vdev_ops->vdev_op_io_start(zio);

		key.vzw_offset = g->vzg_next[z];
		zio = NULL;
		if ((w = avl_find(&g->vzg_pending, &key, NULL)) != NULL) {
			zio = w->vzw_zio;
			avl_remove(&g->vzg_pending, w);
			kmem_free(w, sizeof (*w));
		}
	}
	mutex_exit(&g->vzg_lock);
	return (B_TRUE);
}

/*
 * A write to a zoned leaf is done.  Only the ones issued from
 * vdev_zoned_io_start() have io_delay set; the others never reached the
 * device.
 */
void
vdev_zoned_io_done(zio_t *zio)
{
	vdev_t *vd = zio->io_vd;
	vdev_zone_gate_t *g = vd->vdev_zgate;

	if (g == NULL || zio->io_type != ZIO_TYPE_WRITE)
		return;

	uint64_t z = zio->io_offset >> vd->vdev_zone_shift;
	if (z >= g->vzg_nzones ||
	    vd->vdev_zones[z].vz_type == ZONE_TYPE_CONVENTIONAL)
		return;

	mutex_enter(&g->vzg_lock);
	if (zio->io_delay != 0) {
		ASSERT3U(g->vzg_inflight[z], >, 0);
		g->vzg_inflight[z]--;
	}
	if (zio->io_error != 0)
		vdev_zoned_break(vd, z);
	mutex_exit(&g->vzg_lock);
}

/*
 * Reset the zone under the metaslab at offset of a zoned top-level vdev
 * on every leaf, so that it can be written from its start again.  Fails
 * with EBUSY, changing nothing, while a write to it is still waiting or
 * in flight on any leaf.
 */
int
vdev_zoned_reset(vdev_t *tvd, uint64_t offset)
{
	uint64_t nleaves = tvd->vdev_ops->vdev_op_leaf ? 1 :
	    tvd->vdev_children;
	int error = 0;

	for (int pass = 0; pass < 2 && error == 0; pass++) {
		for (uint64_t c = 0; c < nleaves; c++) {
			vdev_t *lvd = tvd->vdev_ops->vdev_op_leaf ? tvd :
			    tvd->vdev_child[c];
			vdev_zone_gate_t *g = lvd->vdev_zgate;

			if (g == NULL)
				continue;
			uint64_t start = vdev_zoned_xlate(lvd, offset) +
			    vdev_label_start_size(lvd);
			uint64_t z = start >> lvd->vdev_zone_shift;
			if (z >= g->vzg_nzones)
				continue;

			mutex_enter(&g->vzg_lock);
			vdev_zone_wait_t key = { .vzw_offset = start }, *w;
			avl_index_t where;
			if ((w = avl_find(&g->vzg_pending, &key,
			    &where)) == NULL) {
				w = avl_nearest(&g->vzg_pending, where,
				    AVL_AFTER);
			}
			boolean_t busy = (g->vzg_inflight[z] != 0 ||
			    (w != NULL && w->vzw_offset <
			    start + (1ULL << lvd->vdev_zone_shift)));
			if (pass == 0) {
				mutex_exit(&g->vzg_lock);
				if (busy)
					error = SET_ERROR(EBUSY);
				continue;
			}
			ASSERT(!busy);
			int err = lvd->vdev_ops->vdev_op_zone_reset == NULL ?
			    0 : lvd->vdev_ops->vdev_op_zone_reset(lvd, start);
			if (err == 0) {
				g->vzg_next[z] = start;
				g->vzg_broken[z] = 0;
				g->vzg_fill[z] = 0;
			} else {
				vdev_dbgmsg(lvd, "zoned: reset of zone %llu "
				    "failed, error %d", (u_longlong_t)z, err);
				vdev_zoned_break(lvd, z);
				error = err;
			}
			mutex_exit(&g->vzg_lock);
		}
	}
	return (error);
}

/*
 * True if a DVA of bp is in a sequential zone, where the block cannot be
 * rewritten in place.
 */
boolean_t
vdev_zoned_bp_seq(spa_t *spa, const blkptr_t *bp)
{
	for (int d = 0; d < BP_GET_NDVAS(bp); d++) {
		const dva_t *dva = &bp->blk_dva[d];
		vdev_t *vd = vdev_lookup_top(spa, DVA_GET_VDEV(dva));

		if (vd == NULL || vd->vdev_zoned_mg == NULL)
			continue;
		uint64_t m = DVA_GET_OFFSET(dva) >> vd->vdev_ms_shift;
		if (m < vd->vdev_ms_count &&
		    vd->vdev_ms[m]->ms_group == vd->vdev_zoned_mg)
			return (B_TRUE);
	}
	return (B_FALSE);
}

ZFS_MODULE_PARAM(zfs, zfs_, zoned_enabled, INT, ZMOD_RW,
	"Accept host-managed zoned devices");

ZFS_MODULE_PARAM(zfs, zfs_, zoned_max_open, UINT, ZMOD_RW,
	"Most sequential zones of a vdev to write to at once");

/*
 * ==========================================================================
 * Logical zones (GC stage 2)
 *
 * The live blocks of a zone that the rewrite of vdev_zoned_gc.c cannot
 * move, because a snapshot, a clone or the dedup table holds them, are
 * copied to other zones instead, and their old DVAs are remapped to the
 * copies, the way device removal remaps a whole vdev.  The zone's
 * metaslab is then retired: it is never allocated from again, so its
 * DVAs are never handed out twice, and offset-keyed tables such as the
 * BRT stay right.  Once the zone is reset its physical zone becomes a new
 * metaslab at the end of the vdev, with a new logical zone number; the
 * vdev's allocatable size grows by a zone and its capacity stays the
 * same.
 *
 * vdev_zone_l2p maps each metaslab to its physical zone (identity until
 * the first retirement), with ZONE_L2P_RETIRED set on a retired one and
 * ZONE_L2P_NONE once its zone has been reused.  vdev_zone_remaps holds,
 * per retired metaslab, the moved ranges in source order.  Both are kept
 * in one MOS object named from the top-level vdev's ZAP, and read before
 * the metaslabs are created.
 * ==========================================================================
 */

#define	ZONE_L2P_RETIRED	(1ULL << 63)
#define	ZONE_L2P_NONE		UINT64_MAX
#define	VDEV_TOP_ZAP_ZONED_MAP	"org.openzfs:zoned_map"
#define	ZONE_REMAP_WORDS	4	/* src, len, dst vdev, dst offset */

typedef struct vdev_zone_remap {
	avl_node_t	vzr_node;
	uint64_t	vzr_msid;
	uint64_t	vzr_n;
	uint64_t	vzr_cap;
	uint64_t	*vzr_ent;
} vdev_zone_remap_t;

static int
vdev_zone_remap_compare(const void *a, const void *b)
{
	const vdev_zone_remap_t *ra = a, *rb = b;

	return (TREE_CMP(ra->vzr_msid, rb->vzr_msid));
}

void
vdev_zoned_map_init(vdev_t *vd)
{
	rw_init(&vd->vdev_zone_map_lock, NULL, RW_DEFAULT, NULL);
	avl_create(&vd->vdev_zone_remaps, vdev_zone_remap_compare,
	    sizeof (vdev_zone_remap_t), offsetof(vdev_zone_remap_t, vzr_node));
}

void
vdev_zoned_map_fini(vdev_t *vd)
{
	vdev_zone_remap_t *r;
	void *cookie = NULL;

	while ((r = avl_destroy_nodes(&vd->vdev_zone_remaps, &cookie)) !=
	    NULL) {
		if (r->vzr_cap != 0) {
			vmem_free(r->vzr_ent, r->vzr_cap * ZONE_REMAP_WORDS *
			    sizeof (uint64_t));
		}
		kmem_free(r, sizeof (*r));
	}
	avl_destroy(&vd->vdev_zone_remaps);
	if (vd->vdev_zone_l2p != NULL) {
		vmem_free(vd->vdev_zone_l2p,
		    vd->vdev_zone_nl2p * sizeof (uint64_t));
	}
	vd->vdev_zone_l2p = NULL;
	vd->vdev_zone_nl2p = 0;
	rw_destroy(&vd->vdev_zone_map_lock);
}

/* Zones before DVA 0 (vdev_label_start_size()). */
static uint64_t
vdev_zoned_start_zones(vdev_t *tvd)
{
	uint64_t shift = tvd->vdev_zone_shift;

	return (MAX(VDEV_LABEL_START_SIZE, 1ULL << shift) >> shift);
}

/* The physical zone of metaslab msid.  Called with the map lock held. */
static uint64_t
vdev_zoned_phys_locked(vdev_t *tvd, uint64_t msid)
{
	if (tvd->vdev_zone_l2p != NULL && msid < tvd->vdev_zone_nl2p)
		return (tvd->vdev_zone_l2p[msid] & ~ZONE_L2P_RETIRED);
	return (msid + vdev_zoned_start_zones(tvd));
}

uint64_t
vdev_zoned_phys_zone(vdev_t *tvd, uint64_t msid)
{
	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	uint64_t z = vdev_zoned_phys_locked(tvd, msid);
	rw_exit(&tvd->vdev_zone_map_lock);
	return (z);
}

/* Set the l2p entry of msid, growing the table as an identity map. */
static void
vdev_zoned_l2p_set(vdev_t *tvd, uint64_t msid, uint64_t val)
{
	ASSERT(RW_WRITE_HELD(&tvd->vdev_zone_map_lock));

	if (msid >= tvd->vdev_zone_nl2p) {
		uint64_t n = MAX(msid + 1, tvd->vdev_ms_count);
		uint64_t *l2p = vmem_alloc(n * sizeof (uint64_t), KM_SLEEP);

		for (uint64_t m = 0; m < n; m++) {
			l2p[m] = m < tvd->vdev_zone_nl2p ?
			    tvd->vdev_zone_l2p[m] :
			    m + vdev_zoned_start_zones(tvd);
		}
		if (tvd->vdev_zone_l2p != NULL) {
			vmem_free(tvd->vdev_zone_l2p,
			    tvd->vdev_zone_nl2p * sizeof (uint64_t));
		}
		tvd->vdev_zone_l2p = l2p;
		tvd->vdev_zone_nl2p = n;
	}
	tvd->vdev_zone_l2p[msid] = val;
}

/*
 * The offset on a leaf, past the labels, of a DVA offset of its zoned
 * top-level vdev.
 */
uint64_t
vdev_zoned_xlate(vdev_t *lvd, uint64_t offset)
{
	vdev_t *tvd = lvd->vdev_top;

	if (tvd == NULL || tvd->vdev_zone_l2p == NULL)
		return (offset);

	uint64_t shift = tvd->vdev_zone_shift;
	uint64_t msid = offset >> shift;
	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	uint64_t z = vdev_zoned_phys_locked(tvd, msid);
	rw_exit(&tvd->vdev_zone_map_lock);
	if (z == (ZONE_L2P_NONE & ~ZONE_L2P_RETIRED))
		return (offset);	/* nothing lives there; reads fail */
	return (((z - vdev_zoned_start_zones(tvd)) << shift) +
	    (offset & ((1ULL << shift) - 1)));
}

void
vdev_zoned_retire(vdev_t *tvd, uint64_t msid)
{
	rw_enter(&tvd->vdev_zone_map_lock, RW_WRITER);
	vdev_zoned_l2p_set(tvd, msid,
	    vdev_zoned_phys_locked(tvd, msid) | ZONE_L2P_RETIRED);
	rw_exit(&tvd->vdev_zone_map_lock);
}

void
vdev_zoned_map_add(vdev_t *tvd, uint64_t msid, uint64_t src, uint64_t len,
    uint64_t dvdev, uint64_t doff)
{
	vdev_zone_remap_t key = { .vzr_msid = msid }, *r;

	rw_enter(&tvd->vdev_zone_map_lock, RW_WRITER);
	if ((r = avl_find(&tvd->vdev_zone_remaps, &key, NULL)) == NULL) {
		r = kmem_zalloc(sizeof (*r), KM_SLEEP);
		r->vzr_msid = msid;
		avl_add(&tvd->vdev_zone_remaps, r);
	}
	if (r->vzr_n == r->vzr_cap) {
		uint64_t cap = MAX(r->vzr_cap * 2, 64);
		uint64_t *ent = vmem_alloc(cap * ZONE_REMAP_WORDS *
		    sizeof (uint64_t), KM_SLEEP);
		if (r->vzr_cap != 0) {
			memcpy(ent, r->vzr_ent, r->vzr_n * ZONE_REMAP_WORDS *
			    sizeof (uint64_t));
			vmem_free(r->vzr_ent, r->vzr_cap * ZONE_REMAP_WORDS *
			    sizeof (uint64_t));
		}
		r->vzr_ent = ent;
		r->vzr_cap = cap;
	}
	uint64_t *e = &r->vzr_ent[r->vzr_n * ZONE_REMAP_WORDS];
	ASSERT(r->vzr_n == 0 || src >= e[-4] + e[-3]);
	e[0] = src;
	e[1] = len;
	e[2] = dvdev;
	e[3] = doff;
	r->vzr_n++;
	rw_exit(&tvd->vdev_zone_map_lock);
}

/*
 * Call cb for each moved piece of [offset, offset + size) of a retired
 * metaslab.  B_FALSE if nothing in it has been moved.
 */
boolean_t
vdev_zoned_remap(vdev_t *tvd, uint64_t offset, uint64_t size,
    vdev_zoned_remap_cb_t *cb, void *arg)
{
	vdev_zone_remap_t key, *r;
	boolean_t found = B_FALSE;

	if (tvd->vdev_zone_shift == 0 ||
	    avl_numnodes(&tvd->vdev_zone_remaps) == 0)
		return (B_FALSE);

	key.vzr_msid = offset >> tvd->vdev_ms_shift;
	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	if ((r = avl_find(&tvd->vdev_zone_remaps, &key, NULL)) == NULL) {
		rw_exit(&tvd->vdev_zone_map_lock);
		return (B_FALSE);
	}

	/* The first entry that ends past offset. */
	uint64_t lo = 0, hi = r->vzr_n;
	while (lo < hi) {
		uint64_t mid = (lo + hi) / 2;
		uint64_t *e = &r->vzr_ent[mid * ZONE_REMAP_WORDS];
		if (e[0] + e[1] <= offset)
			lo = mid + 1;
		else
			hi = mid;
	}
	for (uint64_t i = lo; i < r->vzr_n; i++) {
		uint64_t *e = &r->vzr_ent[i * ZONE_REMAP_WORDS];
		if (e[0] >= offset + size)
			break;
		uint64_t s = MAX(offset, e[0]);
		uint64_t end = MIN(offset + size, e[0] + e[1]);
		vdev_t *dvd = vdev_lookup_top(tvd->vdev_spa, e[2]);

		found = B_TRUE;
		if (dvd != NULL)
			cb(dvd, s, e[3] + (s - e[0]), end - s, arg);
	}
	rw_exit(&tvd->vdev_zone_map_lock);
	return (found);
}

/* Marks a leaf child zio that still carries a DVA offset. */
const zio_vsd_ops_t vdev_zoned_remap_vsd_ops = { NULL };

/* True if offset is in a retired metaslab that has moved blocks. */
boolean_t
vdev_zoned_remapped(vdev_t *tvd, uint64_t offset)
{
	vdev_zone_remap_t key;

	if (tvd->vdev_zone_shift == 0 ||
	    avl_numnodes(&tvd->vdev_zone_remaps) == 0)
		return (B_FALSE);
	key.vzr_msid = offset >> tvd->vdev_ms_shift;
	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	boolean_t found = (avl_find(&tvd->vdev_zone_remaps, &key, NULL) !=
	    NULL);
	rw_exit(&tvd->vdev_zone_map_lock);
	return (found);
}

static void
vdev_zoned_remap_child_done(zio_t *zio)
{
	abd_free(zio->io_abd);
}

static void
vdev_zoned_remap_read_cb(vdev_t *dvd, uint64_t src, uint64_t offset,
    uint64_t size, void *arg)
{
	zio_t *zio = arg;

	zio_nowait(zio_vdev_child_io(zio, NULL, dvd, offset,
	    abd_get_offset_size(zio->io_abd, src - zio->io_offset, size),
	    size, ZIO_TYPE_READ, zio->io_priority, 0,
	    vdev_zoned_remap_child_done, NULL));
}

static void
vdev_zoned_remap_nop_cb(vdev_t *dvd, uint64_t src, uint64_t offset,
    uint64_t size, void *arg)
{
	(void) dvd, (void) src, (void) offset, (void) size, (void) arg;
}

/*
 * Called from zio_vdev_io_start() for a zio to a zoned top-level vdev.
 * A read of moved blocks is sent to where they were moved; a repair
 * write there is dropped, since the copy is what is read.  B_FALSE if
 * the zio is not for moved blocks.
 */
boolean_t
vdev_zoned_remap_io(zio_t *zio)
{
	vdev_t *tvd = zio->io_vd;

	if (zio->io_type == ZIO_TYPE_READ &&
	    vdev_zoned_remap(tvd, zio->io_offset, zio->io_size,
	    vdev_zoned_remap_read_cb, zio)) {
		zio_execute(zio);
		return (B_TRUE);
	}
	if (zio->io_type == ZIO_TYPE_WRITE &&
	    vdev_zoned_remap(tvd, zio->io_offset, zio->io_size,
	    vdev_zoned_remap_nop_cb, NULL)) {
		zio_vdev_io_bypass(zio);
		zio_execute(zio);
		return (B_TRUE);
	}
	if (zio->io_vsd_ops == &vdev_zoned_remap_vsd_ops) {
		/* Not moved after all: on to the leaf, at its own offset. */
		zio->io_vsd_ops = NULL;
		zio->io_offset = vdev_zoned_xlate(tvd, zio->io_offset) +
		    vdev_label_start_size(tvd);
	}
	return (B_FALSE);
}

/*
 * The MOS object: [n l2p] [l2p ...] then, per moved range,
 * [msid src len dst-vdev dst-offset].
 */
void
vdev_zoned_map_sync(vdev_t *tvd, dmu_tx_t *tx)
{
	spa_t *spa = tvd->vdev_spa;
	objset_t *mos = spa->spa_meta_objset;
	uint64_t obj = 0, words;

	ASSERT(dmu_tx_is_syncing(tx));
	if (tvd->vdev_top_zap == 0)
		return;

	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	words = 1 + tvd->vdev_zone_nl2p;
	for (vdev_zone_remap_t *r = avl_first(&tvd->vdev_zone_remaps);
	    r != NULL; r = AVL_NEXT(&tvd->vdev_zone_remaps, r))
		words += r->vzr_n * (1 + ZONE_REMAP_WORDS);
	uint64_t *buf = vmem_alloc(words * sizeof (uint64_t), KM_SLEEP);
	uint64_t w = 0;
	buf[w++] = tvd->vdev_zone_nl2p;
	for (uint64_t m = 0; m < tvd->vdev_zone_nl2p; m++)
		buf[w++] = tvd->vdev_zone_l2p[m];
	for (vdev_zone_remap_t *r = avl_first(&tvd->vdev_zone_remaps);
	    r != NULL; r = AVL_NEXT(&tvd->vdev_zone_remaps, r)) {
		for (uint64_t i = 0; i < r->vzr_n; i++) {
			buf[w++] = r->vzr_msid;
			memcpy(&buf[w], &r->vzr_ent[i * ZONE_REMAP_WORDS],
			    ZONE_REMAP_WORDS * sizeof (uint64_t));
			w += ZONE_REMAP_WORDS;
		}
	}
	rw_exit(&tvd->vdev_zone_map_lock);

	if (zap_lookup(mos, tvd->vdev_top_zap, VDEV_TOP_ZAP_ZONED_MAP,
	    sizeof (obj), 1, &obj) != 0) {
		obj = dmu_object_alloc(mos, DMU_OTN_UINT64_METADATA,
		    SPA_OLD_MAXBLOCKSIZE, DMU_OT_NONE, 0, tx);
		VERIFY0(zap_add(mos, tvd->vdev_top_zap,
		    VDEV_TOP_ZAP_ZONED_MAP, sizeof (obj), 1, &obj, tx));
	}
	VERIFY0(dmu_free_range(mos, obj, 0, DMU_OBJECT_END, tx));
	dmu_write(mos, obj, 0, words * sizeof (uint64_t), buf, tx, 0);
	vmem_free(buf, words * sizeof (uint64_t));
}

int
vdev_zoned_map_load(vdev_t *tvd)
{
	spa_t *spa = tvd->vdev_spa;
	objset_t *mos = spa->spa_meta_objset;
	dmu_object_info_t doi;
	uint64_t obj;
	int error;

	if (tvd->vdev_zone_shift == 0 || tvd->vdev_top_zap == 0)
		return (0);
	error = zap_lookup(mos, tvd->vdev_top_zap, VDEV_TOP_ZAP_ZONED_MAP,
	    sizeof (obj), 1, &obj);
	if (error == ENOENT)
		return (0);
	if (error != 0 || (error = dmu_object_info(mos, obj, &doi)) != 0)
		return (error);

	uint64_t size = doi.doi_max_offset;
	if (size < sizeof (uint64_t))
		return (0);
	uint64_t *buf = vmem_alloc(size, KM_SLEEP);
	if ((error = dmu_read(mos, obj, 0, size, buf, DMU_READ_PREFETCH)) ==
	    0) {
		uint64_t words = size / sizeof (uint64_t), w = 1;
		uint64_t n = MIN(buf[0], words - 1);

		rw_enter(&tvd->vdev_zone_map_lock, RW_WRITER);
		for (uint64_t m = 0; m < n; m++)
			vdev_zoned_l2p_set(tvd, m, buf[w++]);
		rw_exit(&tvd->vdev_zone_map_lock);
		while (w + 1 + ZONE_REMAP_WORDS <= words) {
			uint64_t *e = &buf[w];
			if (e[2] == 0)	/* zeros past the last entry */
				break;
			vdev_zoned_map_add(tvd, e[0], e[1], e[2], e[3], e[4]);
			w += 1 + ZONE_REMAP_WORDS;
		}
	}
	vmem_free(buf, size);
	return (error);
}

/* Once the metaslabs exist, mark the retired ones. */
void
vdev_zoned_map_mark(vdev_t *tvd)
{
	rw_enter(&tvd->vdev_zone_map_lock, RW_READER);
	for (uint64_t m = 0; m < tvd->vdev_zone_nl2p &&
	    m < tvd->vdev_ms_count; m++) {
		uint64_t v = tvd->vdev_zone_l2p[m];
		metaslab_t *msp = tvd->vdev_ms[m];

		if (!(v & ZONE_L2P_RETIRED))
			continue;
		mutex_enter(&msp->ms_lock);
		msp->ms_zone_retired = B_TRUE;
		if (v == ZONE_L2P_NONE)
			metaslab_zoned_gone(msp);
		else if (msp->ms_zone_wp == 0)
			tvd->vdev_zone_reborn = B_TRUE;
		mutex_exit(&msp->ms_lock);
	}
	rw_exit(&tvd->vdev_zone_map_lock);
}

static void
vdev_zoned_map_sync_task(void *arg, dmu_tx_t *tx)
{
	vdev_zoned_map_sync(arg, tx);
}

/*
 * Give the physical zones of retired metaslabs that have been reset new
 * metaslabs at the end of their vdevs.  Open context.
 */
void
vdev_zoned_rebirth(spa_t *spa)
{
	vdev_t *rvd = spa->spa_root_vdev;
	dsl_pool_t *dp = spa_get_dsl(spa);
	uint64_t txg = 0;

	spa_config_enter(spa, SCL_ALL, FTAG, RW_WRITER);
	for (uint64_t c = 0; c < rvd->vdev_children; c++) {
		vdev_t *tvd = rvd->vdev_child[c];
		uint64_t oldc = tvd->vdev_ms_count, n = 0;

		if (!tvd->vdev_zone_reborn)
			continue;
		tvd->vdev_zone_reborn = B_FALSE;
		if (txg == 0)
			txg = spa_last_synced_txg(spa) + 1;

		for (uint64_t m = 0; m < oldc; m++) {
			metaslab_t *msp = tvd->vdev_ms[m];

			mutex_enter(&msp->ms_lock);
			boolean_t reuse = (msp->ms_zone_retired &&
			    !msp->ms_zone_gone && msp->ms_zone_wp == 0);
			if (reuse)
				metaslab_zoned_gone(msp);
			mutex_exit(&msp->ms_lock);
			if (!reuse)
				continue;

			rw_enter(&tvd->vdev_zone_map_lock, RW_WRITER);
			uint64_t z = vdev_zoned_phys_locked(tvd, m);
			vdev_zoned_l2p_set(tvd, m, ZONE_L2P_NONE);
			vdev_zoned_l2p_set(tvd, oldc + n, z);
			rw_exit(&tvd->vdev_zone_map_lock);
			zfs_dbgmsg("zoned: vdev %llu zone %llu: metaslab %llu "
			    "retired, now metaslab %llu",
			    (u_longlong_t)tvd->vdev_id, (u_longlong_t)z,
			    (u_longlong_t)m, (u_longlong_t)(oldc + n));
			n++;
		}
		if (n == 0)
			continue;
		tvd->vdev_asize += n << tvd->vdev_ms_shift;
		VERIFY0(vdev_metaslab_init(tvd, txg));
		vdev_config_dirty(tvd);

		dmu_tx_t *tx = dmu_tx_create_assigned(dp, txg);
		dsl_sync_task_nowait(dp, vdev_zoned_map_sync_task, tvd, tx);
		dmu_tx_commit(tx);
	}
	spa_config_exit(spa, SCL_ALL, FTAG);

	if (txg != 0)
		txg_wait_synced(dp, txg);
}
