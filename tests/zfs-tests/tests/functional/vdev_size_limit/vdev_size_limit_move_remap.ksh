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
# Copyright (c) 2026 by Showta Ishizaki. All rights reserved.
#
. $STF_SUITE/tests/functional/vdev_size_limit/vdev_size_limit.kshlib

#
# DESCRIPTION:
# Blocks that a shrink moved and that stay in use are remapped when
# their parent is rewritten, so that the mapping empties although the
# blocks themselves are never rewritten.
#
# STRATEGY:
# 1. Move the blocks of a used mirror as in vdev_size_limit_move_mirror,
#    and destroy the snapshot.
# 2. Overwrite every other 128K record of every file: each indirect
#    block is rewritten, half of the data blocks are not.
# 3. Once condensing has run, at most a quarter of the entries may be
#    left (those of metadata whose parents this test does not rewrite),
#    and the data must read back and scrub cleanly.
#

verify_runnable "global"

function cleanup
{
	log_must set_tunable64 CONDENSE_INDIRECT_OBSOLETE_PCT 25
	log_must set_tunable64 CONDENSE_MIN_MAPPING_BYTES 131072
	vsl_cleanup
}

# Checksums of the live files.
function fs_sums
{
	(cd /$TESTPOOL/fs && for f in $(ls | sort); do
		echo "$f $(xxh128digest $f)"; done)
}

log_onexit cleanup

log_assert "blocks in use are remapped when their parent is rewritten"

log_must set_tunable64 CONDENSE_INDIRECT_OBSOLETE_PCT 5
log_must set_tunable64 CONDENSE_MIN_MAPPING_BYTES 1

vsl_mkfiles $VSL_BIG a b
log_must zpool create -f $TESTPOOL mirror $VSL_DIR/a $VSL_DIR/b
vsl_fill_used $TESTPOOL 900 4 150
typeset mss=$(vsl_ms_size $TESTPOOL)
typeset keep=$(((VSL_BIG * 5 / 8) / mss))
log_must zpool set devsize_limit="$(vsl_devsize $((keep * mss)) 1)" \
    $TESTPOOL mirror-0
log_must zpool wait -t remove $TESTPOOL
log_must zfs destroy $TESTPOOL/fs@snap
log_must wait_freeing $TESTPOOL
typeset before=$(vsl_vim_count $TESTPOOL)
log_note "mapping entries after the move: $before"

for f in /$TESTPOOL/fs/*; do
	typeset n=$(($(stat -c %s $f) / 131072))
	for ((r = 0; r < n; r += 2)); do
		dd if=/dev/urandom of=$f bs=128k seek=$r count=1 \
		    conv=notrunc status=none || log_fail "cannot write $f"
	done
done
typeset sums=$(fs_sums)

typeset after=$before
for ((i = 0; i < 120; i++)); do
	log_must zpool sync $TESTPOOL
	after=$(vsl_vim_count $TESTPOOL)
	(( after * 4 <= before )) && break
	sleep 1
done
log_note "mapping entries after rewriting the parents: $after" \
    "(before $before)"
log_must test "$((after * 4))" -le "$before"

log_must zpool export $TESTPOOL
log_must zpool import -d $VSL_DIR $TESTPOOL
log_must test "$(fs_sums)" = "$sums"
log_must zpool scrub -w $TESTPOOL
log_must check_pool_status $TESTPOOL errors "No known data errors" true

log_pass "blocks in use are remapped when their parent is rewritten"
