#!/bin/bash
# Load null_blk; the azure runner kernel does not ship it, so build it
# out of tree from the matching upstream release when it is missing.
set -eux
grep -E "CONFIG_BLK_DEV_ZONED|CONFIG_BLK_DEV_NULL_BLK|CONFIG_CONFIGFS_FS=" /boot/config-$(uname -r) || true
if ! sudo modprobe null_blk nr_devices=0 2>/dev/null; then
	v=$(uname -r | sed -E 's/^([0-9]+\.[0-9]+).*/\1/')
	d=$RUNNER_TEMP/null_blk; mkdir -p $d
	for f in main.c zoned.c null_blk.h trace.c trace.h; do
		curl -fsSL -o $d/$f \
		    "https://raw.githubusercontent.com/torvalds/linux/v$v/drivers/block/null_blk/$f"
	done
	printf 'ccflags-y += -I$(src)\nobj-m := null_blk.o\nnull_blk-objs := main.o zoned.o trace.o\n' > $d/Kbuild
	make -C /lib/modules/$(uname -r)/build M=$d modules
	sudo insmod $d/null_blk.ko nr_devices=0
fi
sudo modprobe configfs || true
mount | grep -q configfs || sudo mount -t configfs none /sys/kernel/config
ls /sys/kernel/config/nullb/
cat /sys/kernel/config/nullb/features
