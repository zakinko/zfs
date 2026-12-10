#!/bin/sh
# ZFS on the rig: random overwrite throughput and resilver time, SMR against
# the CMR control, with the knobs under test switched.
#
# Needs rig.sh up with SRC=1 (a third, CMR device to resilver from).
set -e
. /var/tmp/rig.env
OUT=${OUT:-/var/tmp/out}
mkdir -p $OUT
P=/sys/module/zfs/parameters
T=${T:-120}

fresh_smr() {	# put the dm-zoned device back to empty, persistent cache clean
	dmzadm --stop $ZDEV >/dev/null 2>&1 || true
	blkzone reset $ZDEV
	yes | dmzadm --format $ZDEV >/dev/null 2>&1
	dmzadm --start $ZDEV >/dev/null 2>&1
	udevadm settle
}
fresh() {	# dev
	if [ "$1" = "$SMR" ]; then fresh_smr; else blkdiscard -f $1 || true; fi
}
bwlog() {	# json tag
	python3 - $1 $2 <<'PY'
import json,sys
j=json.load(open(sys.argv[1]))['jobs'][0]['write']
p=j['clat_ns']['percentile']
print("%-28s bw=%7.1f MiB/s p50=%8.2f ms p99=%9.2f ms p99.9=%9.2f ms max=%9.2f ms" % (
 sys.argv[2], j['bw']/1024, p['50.000000']/1e6, p['99.000000']/1e6,
 p['99.900000']/1e6, j['clat_ns']['max']/1e6))
PY
}

# 1. Random overwrite of a half-full pool.  $3 is a list of
# parameter=value settings to apply first; everything is put back after.
DEFAULTS="zfs_rebuild_drive_managed zfs_rebuild_max_segment zfs_scan_vdev_limit metaslab_lba_weighting_enabled metaslab_df_use_largest_segment zfs_metaslab_fragmentation_threshold zfs_vdev_aggregation_limit zfs_vdev_write_gap_limit"
for k in $DEFAULTS; do eval "def_$k=$(cat $P/$k)"; done
overwrite() {	# tag dev "k=v ..."
	tag=$1; dev=$2
	for k in $DEFAULTS; do eval "echo \$def_$k" > $P/$k; done
	for kv in $3; do echo ${kv#*=} > $P/${kv%%=*}; done
	fresh $dev
	zpool create -f -o ashift=12 -O compression=off -O recordsize=128k \
	    -O atime=off ow $dev
	[ -n "$SMRPROP" ] && zpool set smr=$SMRPROP ow $(zpool list -vHP ow | awk 'NR==2 {print $1}')
	zpool get -H rotational,zoned,smr ow $(zpool list -vHP ow | awk 'NR==2 {print $1}') | awk '{printf "%s=%s ", $2, $3} END {print ""}'
	fio --name=fill --filename=/ow/f --rw=write --bs=1M --size=${FILL:-1500M} \
	    --end_fsync=1 >/dev/null
	fio --name=$tag --filename=/ow/f --rw=randwrite --bs=128k --size=${FILL:-1500M} \
	    --ioengine=psync --numjobs=4 --group_reporting --time_based --runtime=$T \
	    --fsync=32 --write_bw_log=$OUT/$tag --log_avg_msec=5000 \
	    --output-format=json --output=$OUT/$tag.json >/dev/null
	bwlog $OUT/$tag.json "$tag [$3]"
	t0=$(date +%s.%N)
	zpool export ow
	echo "$tag export_s=$(echo "$(date +%s.%N) - $t0" | bc)"
}

# 2. Resilver onto the device under test, healing and sequential.
resilver() {	# tag dev mode(-s or "") ["k=v ..."]
	tag=$1; dev=$2
	for k in $DEFAULTS; do eval "echo \$def_$k" > $P/$k; done
	for kv in $4; do echo ${kv#*=} > $P/${kv%%=*}; done
	fresh $dev
	blkdiscard -f $SRC || true
	zpool create -f -o ashift=12 -O compression=off -O recordsize=128k \
	    -O atime=off rs $SRC
	[ -n "$SMRPROP" ] && zpool set smr=$SMRPROP rs $SRC
	fio --name=fill --filename=/rs/f --rw=write --bs=1M --size=${FILL:-1500M} \
	    --end_fsync=1 >/dev/null
	# fragment it, so the healing resilver walks blocks out of LBA order
	fio --name=frag --filename=/rs/f --rw=randwrite --bs=128k --size=${FILL:-1500M} \
	    --time_based --runtime=45 --end_fsync=1 >/dev/null
	for i in 1 2 3 4; do
		fio --name=small$i --directory=/rs --nrfiles=200 --filesize=64k \
		    --rw=write --bs=16k >/dev/null
	done
	zpool sync rs
	t0=$(date +%s.%N)
	zpool events -c >/dev/null
	zpool attach -f $3 rs $SRC $dev
	zpool wait -t resilver rs
	t1=$(date +%s.%N)
	echo "$tag $(zpool events -vH rs | grep -o 'resilver_type = "[a-z]*"' | tail -1)"
	echo "$tag resilver_s=$(echo "$t1 - $t0" | bc) alloc=$(zpool list -Hpo alloc rs)"
	zpool status rs | grep -E 'scan|resilver' | head -2
	zpool wait -t scrub rs || true
	zpool destroy rs
}

. /var/tmp/rig.env
case ${ROUND:-1} in
1)
overwrite cmr-ow-base $CMR ""
overwrite smr-ow-base $SMR ""
overwrite smr-ow-lba0 $SMR "metaslab_lba_weighting_enabled=0"
overwrite smr-ow-largest $SMR "metaslab_df_use_largest_segment=1"
overwrite smr-ow-frag20 $SMR "zfs_metaslab_fragmentation_threshold=20"
overwrite smr-ow-agg16m $SMR "zfs_vdev_aggregation_limit=16777216 zfs_vdev_write_gap_limit=131072"
overwrite smr-ow-all $SMR "metaslab_lba_weighting_enabled=0 metaslab_df_use_largest_segment=1 zfs_metaslab_fragmentation_threshold=20"
resilver cmr-heal $CMR ""
resilver smr-heal $SMR ""
resilver cmr-seq $CMR -s
resilver smr-seq $SMR -s
;;
2)
# repeat, to see how far single runs scatter
overwrite smr-ow-base2 $SMR ""
overwrite smr-ow-lba0-2 $SMR "metaslab_lba_weighting_enabled=0"
resilver smr-heal2 $SMR ""
resilver smr-seq2 $SMR -s
resilver smr-seq-seg16m $SMR -s "zfs_rebuild_max_segment=16777216 zfs_vdev_aggregation_limit=16777216"
resilver smr-heal-agg16m $SMR "" "zfs_vdev_aggregation_limit=16777216 zfs_vdev_write_gap_limit=131072"
resilver cmr-seq-seg16m $CMR -s "zfs_rebuild_max_segment=16777216 zfs_vdev_aggregation_limit=16777216"
;;
3)
SMRPROP=
# the sequential rebuild, switched on through smr=on (dm-zoned does not
# report a zoned model), against the same with it off
for n in 1 2; do
SMRPROP=on; resilver smr-default-dm-$n $SMR "" "zfs_rebuild_drive_managed=1"
SMRPROP=on; resilver smr-default-off-$n $SMR "" "zfs_rebuild_drive_managed=0"
done
SMRPROP=
;;
esac
