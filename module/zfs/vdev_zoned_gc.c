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
 * Garbage collection of sequential zones.
 *
 * Space freed in a sequential zone comes back only when the whole zone is
 * reset, which metaslab_sync_done() does once every block in it has been
 * freed.  A zone that is mostly garbage but still holds some live blocks
 * would keep its space for ever, so this thread moves the live blocks out
 * of such zones by rewriting them, the way "zfs rewrite -P" does: the block
 * is dirtied and written again, to a new place, keeping its logical birth
 * time, and the old copy is freed.
 *
 * Only blocks that nothing but the live dataset refers to can be moved
 * like that: the block must be born after the dataset's latest snapshot,
 * and be neither deduplicated nor cloned.  The others stay where they are.
 *
 * ZFS has no map from a DVA to the block pointer that holds it, so the
 * victims are found by traversing each dataset, from its latest snapshot
 * on, for level 0 file and volume blocks in the victim zones; several
 * victims are collected per pass to share the traversal.
 *
 * A zone that is still a victim after such a pass holds blocks that
 * others refer to.  Those are copied, range by range, to other zones and
 * the zone is retired, its DVAs remapped to the copies (vdev_zoned.c).
 */

#include <sys/zfs_context.h>
#include <sys/spa.h>
#include <sys/spa_impl.h>
#include <sys/vdev_impl.h>
#include <sys/vdev_zoned.h>
#include <sys/metaslab_impl.h>
#include <sys/dsl_pool.h>
#include <sys/dsl_dataset.h>
#include <sys/dsl_dir.h>
#include <sys/dmu_objset.h>
#include <sys/dmu_traverse.h>
#include <sys/dmu_tx.h>
#include <sys/dbuf.h>
#include <sys/dnode.h>
#include <sys/brt.h>
#include <sys/zthr.h>
#include <sys/dsl_synctask.h>
#include <sys/space_map.h>
#include <sys/zio.h>
#include <sys/abd.h>

/*
 * A zone is a victim once garbage is at least this percentage of what has
 * been written to it.  0 turns the collector off.
 */
static uint_t zfs_zoned_gc_pct = 50;

/* Most victim zones per pass. */
static uint_t zfs_zoned_gc_victims = 4;

/* Seconds between looks at the zones. */
static uint_t zfs_zoned_gc_interval = 5;

/* Zones moved and blocks rewritten, for tests and for the curious. */
static uint64_t zfs_zoned_gc_zones = 0;
static uint64_t zfs_zoned_gc_blocks = 0;

typedef struct zgc_victim {
	uint64_t	zv_vdev;
	uint64_t	zv_start;
	uint64_t	zv_end;
} zgc_victim_t;

typedef struct zgc_block {
	list_node_t	zb_node;
	uint64_t	zb_objset;
	uint64_t	zb_object;
	uint64_t	zb_blkid;
} zgc_block_t;

typedef struct zgc_arg {
	spa_t		*za_spa;
	zgc_victim_t	*za_victims;
	int		za_nvictims;
	kmutex_t	za_lock;	/* datasets are visited in parallel */
	list_t		za_blocks;
} zgc_arg_t;

typedef struct zgc_ds_arg {
	zgc_arg_t	*zda_za;
	uint64_t	zda_objset;
} zgc_ds_arg_t;

/*
 * Garbage in a written sequential zone: what is below its write pointer
 * and not allocated.
 */
static boolean_t
zgc_is_victim(metaslab_t *msp)
{
	uint64_t pct = zfs_zoned_gc_pct;

	if (pct == 0 || msp->ms_zone_wp == 0 || msp->ms_zone_retired)
		return (B_FALSE);
	/* Still being written: leave it to fill up first. */
	if (msp->ms_zone_wp < msp->ms_size &&
	    msp->ms_zone_wp + SPA_MAXBLOCKSIZE <= msp->ms_size)
		return (B_FALSE);

	uint64_t live = metaslab_allocated_space(msp);
	if (live == 0 || live > msp->ms_zone_wp)
		return (B_FALSE);
	return ((msp->ms_zone_wp - live) * 100 >= msp->ms_zone_wp * pct);
}

static int
zgc_find_victims(spa_t *spa, zgc_victim_t *v, int max)
{
	vdev_t *rvd = spa->spa_root_vdev;
	int n = 0;

	spa_config_enter(spa, SCL_ALLOC, FTAG, RW_READER);
	for (uint64_t c = 0; c < rvd->vdev_children && n < max; c++) {
		vdev_t *tvd = rvd->vdev_child[c];

		if (tvd->vdev_zoned_mg == NULL)
			continue;
		for (uint64_t m = 0; m < tvd->vdev_ms_count && n < max; m++) {
			metaslab_t *msp = tvd->vdev_ms[m];

			if (msp->ms_group != tvd->vdev_zoned_mg)
				continue;
			mutex_enter(&msp->ms_lock);
			if (zgc_is_victim(msp)) {
				v[n].zv_vdev = tvd->vdev_id;
				v[n].zv_start = msp->ms_start;
				v[n].zv_end = msp->ms_start + msp->ms_size;
				n++;
			}
			mutex_exit(&msp->ms_lock);
		}
	}
	spa_config_exit(spa, SCL_ALLOC, FTAG);
	return (n);
}

static boolean_t
zgc_bp_in_victim(zgc_arg_t *za, const blkptr_t *bp)
{
	for (int d = 0; d < BP_GET_NDVAS(bp); d++) {
		const dva_t *dva = &bp->blk_dva[d];

		for (int i = 0; i < za->za_nvictims; i++) {
			zgc_victim_t *v = &za->za_victims[i];

			if (DVA_GET_VDEV(dva) == v->zv_vdev &&
			    DVA_GET_OFFSET(dva) >= v->zv_start &&
			    DVA_GET_OFFSET(dva) < v->zv_end)
				return (B_TRUE);
		}
	}
	return (B_FALSE);
}

static int
zgc_traverse_cb(spa_t *spa, zilog_t *zilog, const blkptr_t *bp,
    const zbookmark_phys_t *zb, const dnode_phys_t *dnp, void *arg)
{
	(void) zilog;
	zgc_ds_arg_t *zda = arg;
	zgc_arg_t *za = zda->zda_za;

	if (bp == NULL || BP_IS_HOLE(bp) || BP_IS_EMBEDDED(bp) ||
	    zb->zb_level != 0 || dnp == NULL ||
	    (dnp->dn_type != DMU_OT_PLAIN_FILE_CONTENTS &&
	    dnp->dn_type != DMU_OT_ZVOL))
		return (0);
	if (!zgc_bp_in_victim(za, bp))
		return (0);
	/* Others hold a deduplicated or cloned block: it cannot move. */
	if (BP_GET_DEDUP(bp) || brt_maybe_exists(spa, bp))
		return (0);

	zgc_block_t *b = kmem_alloc(sizeof (*b), KM_SLEEP);
	b->zb_objset = zda->zda_objset;
	b->zb_object = zb->zb_object;
	b->zb_blkid = zb->zb_blkid;
	mutex_enter(&za->za_lock);
	list_insert_tail(&za->za_blocks, b);
	mutex_exit(&za->za_lock);
	return (0);
}

/*
 * Visit one dataset, from its latest snapshot on: what was born before
 * that is held by the snapshot and stays where it is.
 */
static int
zgc_visit_dataset(dsl_pool_t *dp, dsl_dataset_t *ds, void *arg)
{
	(void) dp;
	zgc_ds_arg_t zda = { .zda_za = arg, .zda_objset = ds->ds_object };

	if (ds->ds_is_snapshot)
		return (0);
	return (traverse_dataset(ds, dsl_dataset_phys(ds)->ds_prev_snap_txg,
	    TRAVERSE_PRE | TRAVERSE_PREFETCH_METADATA, zgc_traverse_cb, &zda));
}

/* Rewrite one block in place, physically: it goes to a new DVA. */
static int
zgc_rewrite(spa_t *spa, zgc_block_t *b)
{
	dsl_pool_t *dp = spa_get_dsl(spa);
	dsl_dataset_t *ds;
	objset_t *os;
	dmu_buf_t *db;
	int error;

	dsl_pool_config_enter(dp, FTAG);
	error = dsl_dataset_hold_obj(dp, b->zb_objset, FTAG, &ds);
	if (error != 0) {
		dsl_pool_config_exit(dp, FTAG);
		return (error);
	}
	error = dmu_objset_from_ds(ds, &os);
	dsl_pool_config_exit(dp, FTAG);
	if (error != 0 || ds->ds_is_snapshot) {
		dsl_dataset_rele(ds, FTAG);
		return (error);
	}

	dnode_t *dn;
	if ((error = dnode_hold(os, b->zb_object, FTAG, &dn)) != 0) {
		dsl_dataset_rele(ds, FTAG);
		return (error);
	}
	uint64_t off = b->zb_blkid << dn->dn_datablkshift;
	uint64_t len = dn->dn_datablksz;

	dmu_tx_t *tx = dmu_tx_create(os);
	dmu_tx_hold_write_by_dnode(tx, dn, off, len);
	if ((error = dmu_tx_assign(tx, DMU_TX_WAIT)) != 0) {
		dmu_tx_abort(tx);
		dnode_rele(dn, FTAG);
		dsl_dataset_rele(ds, FTAG);
		return (error);
	}
	error = dmu_buf_hold_by_dnode(dn, off, FTAG, &db, DMU_READ_PREFETCH);
	if (error == 0) {
		if (!dmu_buf_is_dirty(db, tx)) {
			if (spa_feature_is_enabled(spa,
			    SPA_FEATURE_PHYSICAL_REWRITE))
				dmu_buf_will_rewrite(db, tx);
			else
				dmu_buf_will_dirty(db, tx);
			atomic_inc_64(&zfs_zoned_gc_blocks);
		}
		dmu_buf_rele(db, FTAG);
	}
	dmu_tx_commit(tx);
	dnode_rele(dn, FTAG);
	dsl_dataset_rele(ds, FTAG);
	return (error);
}

typedef struct zgc_seg {
	uint64_t	zs_start;
	uint64_t	zs_end;
} zgc_seg_t;

typedef struct zgc_segs {
	zgc_seg_t	*zss_seg;
	uint64_t	zss_n;
	uint64_t	zss_cap;
} zgc_segs_t;

static void
zgc_seg_add(void *arg, uint64_t start, uint64_t size)
{
	zgc_segs_t *ss = arg;

	if (ss->zss_n == ss->zss_cap) {
		uint64_t cap = MAX(ss->zss_cap * 2, 64);
		zgc_seg_t *seg = vmem_alloc(cap * sizeof (zgc_seg_t),
		    KM_SLEEP);
		if (ss->zss_cap != 0) {
			memcpy(seg, ss->zss_seg,
			    ss->zss_n * sizeof (zgc_seg_t));
			vmem_free(ss->zss_seg,
			    ss->zss_cap * sizeof (zgc_seg_t));
		}
		ss->zss_seg = seg;
		ss->zss_cap = cap;
	}
	ss->zss_seg[ss->zss_n].zs_start = start;
	ss->zss_seg[ss->zss_n].zs_end = start + size;
	ss->zss_n++;
}

static void
zgc_copy_done(zio_t *zio)
{
	(void) zio;
}

/* Copy [off, off + len) of tvd to a new allocation; 0 or an error. */
static int
zgc_copy(spa_t *spa, vdev_t *tvd, uint64_t msid, uint64_t off,
    uint64_t len, uint64_t txg)
{
	blkptr_t bp;
	zio_alloc_list_t zal;
	int error;

	BP_ZERO(&bp);
	metaslab_trace_init(&zal);
	error = metaslab_alloc(spa, spa_zoned_class(spa), len, &bp, 1, txg,
	    NULL, 0, &zal, 0, NULL);
	if (error != 0) {
		error = metaslab_alloc(spa, spa_normal_class(spa), len, &bp,
		    1, txg, NULL, 0, &zal, 0, NULL);
	}
	metaslab_trace_fini(&zal);
	if (error != 0)
		return (error);

	const dva_t *dva = &bp.blk_dva[0];
	vdev_t *dvd = vdev_lookup_top(spa, DVA_GET_VDEV(dva));
	abd_t *abd = abd_alloc_for_io(len, B_FALSE);

	zio_t *rio = zio_root(spa, NULL, NULL, ZIO_FLAG_CANFAIL);
	zio_nowait(zio_vdev_child_io(rio, NULL, tvd, off, abd, len,
	    ZIO_TYPE_READ, ZIO_PRIORITY_REMOVAL, ZIO_FLAG_CANFAIL,
	    zgc_copy_done, NULL));
	error = zio_wait(rio);
	if (error == 0) {
		zio_t *wio = zio_root(spa, NULL, NULL, ZIO_FLAG_CANFAIL);
		zio_nowait(zio_vdev_child_io(wio, NULL, dvd,
		    DVA_GET_OFFSET(dva), abd, len, ZIO_TYPE_WRITE,
		    ZIO_PRIORITY_REMOVAL, ZIO_FLAG_CANFAIL, zgc_copy_done,
		    NULL));
		error = zio_wait(wio);
	}
	abd_free(abd);
	if (error != 0) {
		metaslab_free_concrete(dvd, DVA_GET_OFFSET(dva),
		    DVA_GET_ASIZE(dva), B_FALSE);
		return (error);
	}
	vdev_zoned_map_add(tvd, msid, off, len, DVA_GET_VDEV(dva),
	    DVA_GET_OFFSET(dva));
	return (0);
}

/*
 * Syncing context: copy what is still allocated in a victim zone out of
 * it, remap it, retire the zone and free the originals.  The frees and
 * the retirement go into the same txg as the copies' allocations.
 */
static void
zgc_retire_sync(void *arg, dmu_tx_t *tx)
{
	zgc_victim_t *v = arg;
	spa_t *spa = dmu_tx_pool(tx)->dp_spa;
	uint64_t txg = dmu_tx_get_txg(tx);
	zgc_segs_t ss = { 0 };

	spa_config_enter(spa, SCL_STATE | SCL_ALLOC | SCL_VDEV, FTAG, RW_READER);
	vdev_t *tvd = vdev_lookup_top(spa, v->zv_vdev);
	uint64_t msid = v->zv_start >> tvd->vdev_ms_shift;
	metaslab_t *msp = tvd->vdev_ms[msid];

	mutex_enter(&msp->ms_lock);
	if (msp->ms_zone_retired || msp->ms_deferspace != 0 ||
	    msp->ms_allocating_total != 0 || msp->ms_sm == NULL ||
	    spa_has_checkpoint(spa)) {
		mutex_exit(&msp->ms_lock);
		spa_config_exit(spa, SCL_STATE | SCL_ALLOC | SCL_VDEV, FTAG);
		return;
	}
	/* What is allocated: the space map and what has not reached it. */
	zfs_range_tree_t *live = zfs_range_tree_create(NULL, ZFS_RANGE_SEG64,
	    NULL, 0, 0);
	VERIFY0(space_map_load(msp->ms_sm, live, SM_ALLOC));
	zfs_range_tree_walk(msp->ms_unflushed_allocs, zfs_range_tree_add,
	    live);
	zfs_range_tree_walk(msp->ms_unflushed_frees, zfs_range_tree_remove,
	    live);
	zfs_range_tree_walk(msp->ms_freeing, zfs_range_tree_remove, live);
	zfs_range_tree_walk(msp->ms_freed, zfs_range_tree_remove, live);
	zfs_range_tree_walk(live, zgc_seg_add, &ss);
	zfs_range_tree_vacate(live, NULL, NULL);
	msp->ms_zone_retired = B_TRUE;
	mutex_exit(&msp->ms_lock);
	vdev_zoned_retire(tvd, msid);

	uint64_t copied = 0;
	for (uint64_t i = 0; i < ss.zss_n; i++) {
		uint64_t off = ss.zss_seg[i].zs_start;
		while (off < ss.zss_seg[i].zs_end) {
			uint64_t len = MIN(ss.zss_seg[i].zs_end - off,
			    SPA_MAXBLOCKSIZE);
			int error = zgc_copy(spa, tvd, msid, off, len, txg);
			if (error != 0) {
				/* Left where it was; still read from there. */
				zfs_dbgmsg("zoned gc: copy of %llu+%llu "
				    "failed, error %d", (u_longlong_t)off,
				    (u_longlong_t)len, error);
			} else {
				copied += len;
			}
			off += len;
		}
	}

	/*
	 * Free the originals, except what was freed while being copied:
	 * that reached the zone itself, and its copy stays allocated.
	 */
	mutex_enter(&msp->ms_lock);
	for (uint64_t i = 0; i < ss.zss_n; i++) {
		zfs_range_tree_add(live, ss.zss_seg[i].zs_start,
		    ss.zss_seg[i].zs_end - ss.zss_seg[i].zs_start);
	}
	zfs_range_tree_walk(msp->ms_freeing, zfs_range_tree_remove, live);
	mutex_exit(&msp->ms_lock);
	ss.zss_n = 0;
	zfs_range_tree_walk(live, zgc_seg_add, &ss);
	zfs_range_tree_vacate(live, NULL, NULL);
	zfs_range_tree_destroy(live);
	for (uint64_t i = 0; i < ss.zss_n; i++) {
		metaslab_free_concrete(tvd, ss.zss_seg[i].zs_start,
		    ss.zss_seg[i].zs_end - ss.zss_seg[i].zs_start, B_FALSE);
	}
	if (ss.zss_cap != 0)
		vmem_free(ss.zss_seg, ss.zss_cap * sizeof (zgc_seg_t));

	vdev_zoned_map_sync(tvd, tx);
	spa_config_exit(spa, SCL_STATE | SCL_ALLOC | SCL_VDEV, FTAG);
	zfs_dbgmsg("zoned gc: vdev %llu metaslab %llu retired, %llu bytes "
	    "moved", (u_longlong_t)v->zv_vdev, (u_longlong_t)msid,
	    (u_longlong_t)copied);
}

static boolean_t
zgc_reborn_pending(spa_t *spa)
{
	vdev_t *rvd = spa->spa_root_vdev;

	for (uint64_t c = 0; c < rvd->vdev_children; c++) {
		if (rvd->vdev_child[c]->vdev_zone_reborn)
			return (B_TRUE);
	}
	return (B_FALSE);
}

static boolean_t
zgc_check(void *arg, zthr_t *zthr)
{
	(void) zthr;
	spa_t *spa = arg;
	zgc_victim_t v;

	return (zfs_zoned_gc_pct != 0 && spa_writeable(spa) &&
	    spa->spa_zoned_class->mc_groups != 0 && !spa_suspended(spa) &&
	    (zgc_reborn_pending(spa) || zgc_find_victims(spa, &v, 1) != 0));
}

static void
zgc_work(void *arg, zthr_t *zthr)
{
	spa_t *spa = arg;
	int max = MAX(zfs_zoned_gc_victims, 1);
	zgc_arg_t za = { .za_spa = spa };

	za.za_victims = kmem_alloc(max * sizeof (zgc_victim_t), KM_SLEEP);
	za.za_nvictims = zgc_find_victims(spa, za.za_victims, max);
	mutex_init(&za.za_lock, NULL, MUTEX_DEFAULT, NULL);
	list_create(&za.za_blocks, sizeof (zgc_block_t),
	    offsetof(zgc_block_t, zb_node));

	if (za.za_nvictims != 0) {
		dsl_pool_t *dp = spa_get_dsl(spa);

		dsl_pool_config_enter(dp, FTAG);
		(void) dmu_objset_find_dp(dp, dp->dp_root_dir_obj,
		    zgc_visit_dataset, &za, DS_FIND_CHILDREN);
		dsl_pool_config_exit(dp, FTAG);

		uint64_t n = 0;
		zgc_block_t *b;
		while ((b = list_remove_head(&za.za_blocks)) != NULL) {
			if (!zthr_iscancelled(zthr))
				(void) zgc_rewrite(spa, b);
			kmem_free(b, sizeof (*b));
			n++;
		}
		/* The frees reach the space maps with the next txgs. */
		txg_wait_synced(spa_get_dsl(spa), 0);
		atomic_add_64(&zfs_zoned_gc_zones, za.za_nvictims);
		zfs_dbgmsg("zoned gc: %d zones, %llu blocks rewritten",
		    za.za_nvictims, (u_longlong_t)n);

		/*
		 * A victim that stays one after a pass of its own holds
		 * blocks the rewrite cannot move: copy and retire it.
		 */
		for (int i = 0; i < za.za_nvictims && !zthr_iscancelled(zthr);
		    i++) {
			zgc_victim_t *v = &za.za_victims[i];
			boolean_t retire = B_FALSE;

			spa_config_enter(spa, SCL_ALLOC, FTAG, RW_READER);
			vdev_t *tvd = vdev_lookup_top(spa, v->zv_vdev);
			metaslab_t *msp =
			    tvd->vdev_ms[v->zv_start >> tvd->vdev_ms_shift];
			mutex_enter(&msp->ms_lock);
			if (zgc_is_victim(msp) && ++msp->ms_zone_gc_tries > 1)
				retire = B_TRUE;
			mutex_exit(&msp->ms_lock);
			spa_config_exit(spa, SCL_ALLOC, FTAG);
			if (retire) {
				(void) dsl_sync_task(spa_name(spa), NULL,
				    zgc_retire_sync, v, 0,
				    ZFS_SPACE_CHECK_NONE);
			}
		}
	}

	if (zgc_reborn_pending(spa) && !zthr_iscancelled(zthr))
		vdev_zoned_rebirth(spa);

	list_destroy(&za.za_blocks);
	mutex_destroy(&za.za_lock);
	kmem_free(za.za_victims, max * sizeof (zgc_victim_t));
}

void
vdev_zoned_gc_start(spa_t *spa)
{
	ASSERT0P(spa->spa_zoned_gc_zthr);
	spa->spa_zoned_gc_zthr = zthr_create_timer("z_zoned_gc", zgc_check,
	    zgc_work, spa, SEC2NSEC(MAX(zfs_zoned_gc_interval, 1)),
	    minclsyspri);
}

ZFS_MODULE_PARAM(zfs, zfs_, zoned_gc_pct, UINT, ZMOD_RW,
	"Garbage percentage of a sequential zone that makes it a GC victim");

ZFS_MODULE_PARAM(zfs, zfs_, zoned_gc_victims, UINT, ZMOD_RW,
	"Most sequential zones to collect per pass");

ZFS_MODULE_PARAM(zfs, zfs_, zoned_gc_interval, UINT, ZMOD_RW,
	"Seconds between looks for sequential zones to collect");

ZFS_MODULE_PARAM(zfs, zfs_, zoned_gc_zones, U64, ZMOD_RD,
	"Sequential zones collected");

ZFS_MODULE_PARAM(zfs, zfs_, zoned_gc_blocks, U64, ZMOD_RD,
	"Blocks rewritten out of sequential zones");
