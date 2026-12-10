#!/bin/sh
# Build scsi_debug out of tree with a zoned_cap= parameter, so that the
# disk reports a ZONED value in its Block Device Characteristics VPD page
# (B1h, byte 8 bits 5:4) and a 7200 rpm medium.  Stock scsi_debug reports
# a solid state medium and no ZONED value, and there is no other way to
# get a drive managed SMR disk in front of sd without the hardware.
#
# usage: scsi-debug-zoned.sh <dir>   (leaves <dir>/scsi_debug.ko)
set -e
d=$1
mkdir -p $d
v=$(uname -r | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
for f in scsi_debug.c sd.h scsi_logging.h; do
	curl -fsSL https://raw.githubusercontent.com/torvalds/linux/v$v/drivers/scsi/$f -o $d/$f
done
python3 - $d/scsi_debug.c <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="\tarr[1] = 1;\t/* non rotating medium (e.g. solid state) */\n"
assert old in s
s=s.replace(old, old+"""\tif (sdeb_zoned_cap) {
\t\tarr[0] = 0x1c;\t/* 7200 rpm */
\t\tarr[1] = 0x20;
\t\tarr[4] = (sdeb_zoned_cap & 0x3) << 4;\t/* ZONED */
\t}
""")
old="module_param_named(zbc, sdeb_zbc_model_s, charp, S_IRUGO);\n"
assert old in s
s=s.replace(old, old+"module_param_named(zoned_cap, sdeb_zoned_cap, int, S_IRUGO);\n")
i=s.index("static int inquiry_vpd_b1(")
s=s[:i]+"static int sdeb_zoned_cap;\n\n"+s[i:]
open(p,"w").write(s)
PY
echo 'obj-m := scsi_debug.o' > $d/Makefile
make -s -C /lib/modules/$(uname -r)/build M=$d modules
ls -l $d/scsi_debug.ko
