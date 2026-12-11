#!/bin/sh
# shellcheck disable=SC2154
#
# On an I/O error, ask the disk whether one of its storage elements (a
# head and its surface) is failing, and if so suggest how to shrink the
# vdev so that the element can be removed.  Nothing is changed: removing
# an element truncates the disk and cannot be undone.
#
# The disk is asked with GET PHYSICAL ELEMENT STATUS (SBC-4, SERVICE
# ACTION IN(16) 0x9e, service action 0x17), through sg_get_elem_status(8)
# of sg3_utils.  Its response is a 32-byte header and one 32-byte
# descriptor per element: the element identifier in bytes 4-7, the
# element type in byte 14 (1: storage element), its health in byte 15
# (0x65-0xcf: outside the manufacturer's limits; 0xfb-0xff:
# depopulation in progress or done), and the capacity, in logical
# blocks, that removing it costs in bytes 16-23.  These offsets are those
# sg3_utils decodes (decode_elem_status_desc()); no draft of SBC-4 was
# at hand to check them against.
#
# Exit codes:
#   0: a suggestion was logged
#   3: nothing to suggest
#   9: internal error, or sg_get_elem_status(8) is missing

[ -f "${ZED_ZEDLET_DIR}/zed.rc" ] && . "${ZED_ZEDLET_DIR}/zed.rc"
. "${ZED_ZEDLET_DIR}/zed-functions.sh"

[ -n "${ZEVENT_POOL}" ] || exit 9
[ -n "${ZEVENT_VDEV_PATH}" ] || exit 9
zed_check_cmd sg_get_elem_status od blockdev || exit 9

rate_limit_tag="${ZEVENT_POOL};${ZEVENT_VDEV_GUID:-0};depop-suggest"
zed_rate_limit "${rate_limit_tag}" || exit 3

# The disk that holds the vdev's partition.
part="$(readlink -f "${ZEVENT_VDEV_PATH}")"
disk="/dev/$(lsblk -no pkname "${part}" 2>/dev/null)"
[ "${disk}" = "/dev/" ] && disk="${part}"

bytes="$(sg_get_elem_status -r "${disk}" 2>/dev/null |
    od -An -tu1 -v)" || exit 3
[ -n "${bytes}" ] || exit 3

# Print "id lost_blocks" for each storage element outside its limits.
failing="$(echo "${bytes}" | awk '
	{ for (i = 1; i <= NF; i++) b[n++] = $i }
	END {
		ret = b[4] * 16777216 + b[5] * 65536 + b[6] * 256 + b[7]
		for (k = 0; k < ret && 32 + 32 * k + 31 < n; k++) {
			o = 32 + 32 * k
			id = b[o + 4] * 16777216 + b[o + 5] * 65536 + \
			    b[o + 6] * 256 + b[o + 7]
			cap = 0
			for (j = 16; j < 24; j++)
				cap = cap * 256 + b[o + j]
			if (b[o + 14] == 1 && b[o + 15] >= 101 &&
			    b[o + 15] <= 207)
				printf "%d %d\n", id, cap
		}
	}')"
[ -n "${failing}" ] || exit 3

bsize="$(blockdev --getss "${disk}")"
psize="$(blockdev --getsize64 "${part}")"
lost="$(echo "${failing}" | awk -v bs="${bsize}" \
    '{ s += $2 * bs } END { printf "%d\n", s }')"
ids="$(echo "${failing}" | awk '{ printf "%s%d", (NR > 1 ? "," : ""), $1 }')"
top="$(zpool status -P "${ZEVENT_POOL}" 2>/dev/null | awk -v p="${part}" '
	$1 ~ /^(mirror|raidz[0-9]*|draid)/ { top = $1 }
	$1 == p { print top; exit }')"

zed_log_msg "pool ${ZEVENT_POOL}: ${disk} reports storage element(s)" \
    "${ids} outside the manufacturer's limits; removing them costs" \
    "${lost} bytes.  Suggested, by hand:" \
    "zpool set devsize_limit=$((psize - lost)) ${ZEVENT_POOL} ${top:-<vdev>};" \
    "zpool wait -t remove ${ZEVENT_POOL};" \
    "zpool offline ${ZEVENT_POOL} ${ZEVENT_VDEV_PATH};" \
    "sg_rem_rest_elem --remove --element=<id> ${disk};" \
    "shrink the partition to $((psize - lost)) bytes;" \
    "zpool online ${ZEVENT_POOL} ${ZEVENT_VDEV_PATH}"
echo "${disk} elements ${ids} lost ${lost} devsize_limit $((psize - lost))" \
    "vdev ${top:-?}"
exit 0
