#!/bin/sh
# Show that the rig behaves like DM-SMR next to the CMR control, using raw
# fio on the block devices.  Output: per-second bandwidth logs and a summary.
set -e
. /var/tmp/rig.env
OUT=${OUT:-/var/tmp/out}
mkdir -p $OUT
run() {	# tag dev rw bs runtime
	fio --name=$1 --filename=$2 --rw=$3 --bs=$4 --direct=1 --ioengine=libaio \
	    --iodepth=16 --time_based --runtime=$5 --size=100% \
	    --write_bw_log=$OUT/$1 --write_lat_log=$OUT/$1 --log_avg_msec=1000 \
	    --output-format=json --output=$OUT/$1.json >/dev/null
	python3 - $OUT/$1.json $1 <<'PY'
import json,sys
j=json.load(open(sys.argv[1]))['jobs'][0]
w=j['write'] if j['write']['io_bytes'] else j['read']
p=w['clat_ns']['percentile']
print("%-14s bw=%7.1f MiB/s iops=%7.0f p50=%8.2f ms p99=%8.2f ms p99.9=%8.2f ms max=%8.2f ms" % (
 sys.argv[2], w['bw']/1024, w['iops'], p['50.000000']/1e6, p['99.000000']/1e6,
 p['99.900000']/1e6, w['clat_ns']['max']/1e6))
PY
	# per-second write bandwidth, to see the cliff when the cache fills
	awk -F, '{printf "%s ", int($2/1024)} END {print ""}' $OUT/$1_bw.1.log | sed "s/^/$1 per-sec MiB\/s: /"
}
T=${T:-90}
run cmr-seqw $CMR write 1M 30
run smr-seqw $SMR write 1M 30
run cmr-randw $CMR randwrite 64k $T
run smr-randw $SMR randwrite 64k $T
run cmr-randr $CMR randread 64k 20
run smr-randr $SMR randread 64k 20
