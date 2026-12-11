#!/bin/bash
#
# Feed io-depop-suggest.sh a GET PHYSICAL ELEMENT STATUS response that
# says one storage element is outside its limits, the way the fields are
# laid out for sg_get_elem_status(8), and check what it suggests.  No
# fake disk answers the command itself.
#
set -u
W=/var/tmp/vdev-shrink-gpes
mkdir -p $W/bin
cleanup() { zpool destroy -f gptank 2>/dev/null; losetup -d $L1 $L2 2>/dev/null; rm -rf $W; }
trap cleanup EXIT

# Header: 2 descriptors, 2 returned.  Element 1: health 0x10 (within
# limits), 1000 blocks.  Element 2: health 0x80 (outside), 131072
# blocks.  The capacity is in logical blocks of the disk.
python3 - $W/gpes.bin <<'PY'
import struct, sys
h = struct.pack(">IIIHH", 2, 2, 0, 0, 0) + bytes(16)
def d(eid, health, cap):
    return (bytes(4) + struct.pack(">I", eid) + bytes(5) + bytes([0]) +
            bytes([1, health]) + struct.pack(">Q", cap) + bytes(8))
open(sys.argv[1], "wb").write(h + d(1, 0x10, 1000) + d(2, 0x80, 131072))
PY
echo "# sg_get_elem_status --inhex (decoding our response)"
sg_get_elem_status -V 2>&1 | head -1
dpkg -s sg3-utils 2>/dev/null | grep '^Version'
od -An -tx1 -v $W/gpes.bin
sg_get_elem_status --inhex=$W/gpes.bin --raw -vvv 2>&1 || true
sg_get_elem_status --inhex=$W/gpes.bin --raw --maxlen=96 2>&1 || true
printf '#!/bin/sh\ncat %s\n' $W/gpes.bin > $W/bin/sg_get_elem_status
chmod +x $W/bin/sg_get_elem_status

truncate -s 1G $W/a $W/b
L1=$(losetup -f --show $W/a); L2=$(losetup -f --show $W/b)
zpool create -f gptank mirror $L1 $L2
echo "# zedlet"
out=$(PATH=$W/bin:$PATH ZED_ZEDLET_DIR=$PWD/cmd/zed/zed.d \
    ZED_RUNDIR=$W ZEVENT_POOL=gptank ZEVENT_VDEV_PATH=$L1 \
    ZEVENT_VDEV_GUID=1 sh cmd/zed/zed.d/io-depop-suggest.sh)
rc=$?
echo "$out"; echo "[rc=$rc]"
bs=$(blockdev --getss $L1); ps=$(blockdev --getsize64 $L1)
want="$L1 elements 2 lost $((131072 * bs)) devsize_limit $((ps - 131072 * bs)) vdev mirror-0"
echo "expected: $want"
test "$out" = "$want" && echo "suggestion ok"
