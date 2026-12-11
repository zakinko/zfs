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

#ifndef _SYS_VDEV_ZONED_H
#define	_SYS_VDEV_ZONED_H

#include <sys/spa.h>

#ifdef	__cplusplus
extern "C" {
#endif

/*
 * One zone of a host-managed leaf, from the report libzfs passed in.
 * vz_wp is the write pointer in bytes from the start of the zone.
 */
typedef struct vdev_zone {
	uint8_t		vz_type;	/* ZONE_TYPE_* */
	uint8_t		vz_cond;	/* ZONE_COND_* */
	uint64_t	vz_wp;
} vdev_zone_t;

extern int zfs_zoned_enabled;

extern void vdev_zoned_parse(vdev_t *vd, nvlist_t *nv);
extern void vdev_zoned_parse_top(vdev_t *vd, nvlist_t *nv);
extern void vdev_zoned_config_generate(vdev_t *vd, nvlist_t *nv);
extern void vdev_zoned_copy(vdev_t *svd, vdev_t *dvd);
extern void vdev_zoned_free(vdev_t *vd);
extern int vdev_zoned_open(vdev_t *vd, uint64_t zone_size, uint64_t psize);
extern int vdev_zoned_open_top(vdev_t *vd);
extern boolean_t vdev_zoned_ms_seq(vdev_t *vd, uint64_t msid);
extern uint64_t vdev_zoned_count(vdev_t *rvd);
extern uint64_t vdev_zoned_ms_wp(vdev_t *vd, uint64_t msid);
extern boolean_t vdev_zoned_ms_dead(vdev_t *vd, uint64_t msid);
extern uint64_t vdev_zoned_max_open(vdev_t *vd);
extern void vdev_zoned_fill(vdev_t *vd, uint64_t offset, uint64_t size);
extern boolean_t vdev_zoned_io_start(zio_t *zio);
extern void vdev_zoned_io_done(zio_t *zio);
extern int vdev_zoned_reset(vdev_t *vd, uint64_t offset);
extern void vdev_zoned_gc_start(spa_t *spa);

typedef void vdev_zoned_remap_cb_t(vdev_t *vd, uint64_t src,
    uint64_t offset, uint64_t size, void *arg);

extern void vdev_zoned_map_init(vdev_t *vd);
extern void vdev_zoned_map_fini(vdev_t *vd);
extern int vdev_zoned_map_load(vdev_t *vd);
extern void vdev_zoned_map_mark(vdev_t *vd);
extern uint64_t vdev_zoned_phys_zone(vdev_t *vd, uint64_t msid);
extern void vdev_zoned_retire(vdev_t *vd, uint64_t msid);
extern uint64_t vdev_zoned_xlate(vdev_t *lvd, uint64_t offset);
extern boolean_t vdev_zoned_remap(vdev_t *vd, uint64_t offset,
    uint64_t size, vdev_zoned_remap_cb_t *cb, void *arg);
extern boolean_t vdev_zoned_remap_io(zio_t *zio);
extern boolean_t vdev_zoned_remapped(vdev_t *vd, uint64_t offset);
extern const zio_vsd_ops_t vdev_zoned_remap_vsd_ops;
extern void vdev_zoned_map_add(vdev_t *vd, uint64_t msid, uint64_t src,
    uint64_t len, uint64_t dvdev, uint64_t doff);
extern void vdev_zoned_map_sync(vdev_t *vd, dmu_tx_t *tx);
extern void vdev_zoned_rebirth(spa_t *spa);
extern boolean_t vdev_zoned_bp_seq(spa_t *spa, const blkptr_t *bp);

#ifdef	__cplusplus
}
#endif

#endif	/* _SYS_VDEV_ZONED_H */
