#!/bin/sh

# SPDX-License-Identifier: GPL-2.0
#
# SquashFS + OverlayFS root: stack a writable OverlayFS upper, taken from the
# disk chosen during first-boot setup, on top of the read-only SquashFS lower.
#
# Runs in /scripts/local-bottom, i.e. AFTER mountroot() has mounted the underlay
# partition read-only at ${rootmnt} and BEFORE /init moves /run into the new
# root. That placement is the only one that works, for two independent reasons:
#
#   1. /scripts/local is sourced *after* init-premount (line 249 of /init), so
#      anything init-premount defines -- including a mountroot() override -- is
#      clobbered by the stock definition. There is no way to take over the root
#      mount from init-premount.
#   2. local-bottom runs at /init line 266, init-bottom at line 277. The
#      init-bottom/udev script moves the /dev tmpfs into ${rootmnt}/dev and then
#      does `rm -rf /dev`, so the initramfs /dev (and every /dev/loopN and
#      /dev/sdX) is gone by then. This script needs those device nodes.
#
# What local-bottom gives us is exactly the window we need: the underlay is
# mounted, so /boot/armbian/rootfs.squashfs is reachable; /dev is still the
# initramfs devtmpfs; and /run is still the initramfs tmpfs, so the mounts made
# here are carried into the new root by the `mount -n -o move /run
# ${rootmnt}/run` at /init line 281.
#
# run-init (klibc) then nukes the initramfs root and bind-mounts ${rootmnt}
# over /. Its nuke_dir() recurses only into entries whose st_dev matches / --
# every mount under /run differs -- so the upper and the squashfs loop mount
# survive it, and the overlay at ${rootmnt} becomes the new root.
#
# Only tools present in a stock Armbian initramfs are used: klibc sh, cat, dd,
# sleep, mkdir, mount, umount, losetup, blkid, modprobe, udevadm. No partitioning
# or formatting tool is needed, because this script never partitions or formats
# anything -- see the safety note below.
#
# The script never panics. A missing or unusable disk leaves the root exactly as
# mountroot() left it: the underlay, read-only. A board must stay bootable.
#
# Safety (the whole point of claim_existing_overlay):
#   a filesystem is OURS only if <upper>/state/marker reads
#   "ARMBIAN_OVL_MARKER v1 uuid=<its own UUID>". The ext4 label is a pre-filter,
#   never the authorization. The check is read-only.
#
# This script is claim-only by design: it never partitions, formats or wipes.
# Preparing a disk is a one-time, explicitly confirmed action performed by
# armbian-squashfs-overlay-setup on first boot, where the operator sees the disk
# list and the warning. A disk without our marker is therefore ignored here, and
# the boot falls back to a writable ext4 root.

# shellcheck disable=SC2317 # invoked via /scripts/.../ORDER with $1
case "${1}" in
	prereqs)
		echo ""
		exit 0
		;;
esac

# Diagnostics go to stderr, never stdout: helpers are called as
# `dev="$(claim_named_disk ...)"` and must emit ONLY the device path on stdout.
# Writing the log line to stdout prefixed the captured value with
# "squashfs-overlay: ...", so `[ -b "${dev}" ]` failed and a usable disk was
# thrown away as unusable.
log() {
	echo "squashfs-overlay: ${*}" >&2
}

warn() {
	echo "squashfs-overlay: WARNING: ${*}" >&2
}

# Is $1 a whole disk (not a partition, not a virtual/ram device)?
#
# The whitelist has to come first: `nvme0n1` and `mmcblk0` both end in a digit,
# so any "ends in a digit => partition" test would reject them.
is_whole_disk() {
	case "$1" in
		sd[a-z] | hd[a-z] | vd[a-z]) return 0 ;;
		nvme[0-9]n[0-9]) return 0 ;;
		mmcblk[0-9]) return 0 ;;
	esac
	# Everything else that /sys/class/block can hold is a partition or a
	# device we do not want: mmcblk0boot0/mmcblk0rpmb, nvme0n1p1, sdX1, and the
	# ram/dm/md/loop/zram/sr families.
	return 1
}

# Partition suffix for $1, or empty when $1 is already a whole disk.
partition_suffix() {
	case "$1" in
		mmcblk[0-9] | nvme[0-9]n[0-9]) echo "p" ;;
		*) echo "" ;;
	esac
}

# Read LABEL of a block device without a blkid cache (the initramfs has none).
probe_label() {
	[ -b "$1" ] || return 1
	blkid -p -c /dev/null -o value -s LABEL "$1" 2> /dev/null || return 1
}

probe_uuid() {
	[ -b "$1" ] || return 1
	blkid -p -c /dev/null -o value -s UUID "$1" 2> /dev/null || return 1
}

# The marker lives at <upper>/state/marker and pins the filesystem to this
# board by UUID. It is the ONLY thing that authorizes treating an existing
# filesystem as ours; a matching ext4 label alone is not enough, because a
# label is 16 bytes of user-visible text that any other tool could have set.
#
# Written only by armbian-squashfs-overlay-setup, after the operator has picked
# the disk and confirmed the warning, and read back by verify_overlay_marker()
# before the filesystem is trusted.
OVERLAY_MARKER_MAGIC="ARMBIAN_OVL_MARKER"
OVERLAY_MARKER_VERSION="v1"

# $1 = mount point of the candidate filesystem, $2 = expected fs UUID.
# Returns 0 only when the marker exists, has the right magic and version, and
# its recorded UUID equals the filesystem's actual UUID.
#
# No grep/sed/awk in the initramfs, so the parse is `read` + `case`.
verify_overlay_marker() {
	mnt="$1"
	expect_uuid="$2"
	marker_file="${mnt}/state/marker"

	[ -r "${marker_file}" ] || return 1

	while read -r m1 m2 m3 m4; do
		case "${m1} ${m2}" in
			"${OVERLAY_MARKER_MAGIC} ${OVERLAY_MARKER_VERSION}")
				# $m3 must be exactly "uuid=<actual uuid of this filesystem>".
				case "${m3}" in
					"uuid=${expect_uuid}") return 0 ;;
				esac
				# Right magic, wrong/tampered UUID: not ours.
				return 1
				;;
		esac
	done < "${marker_file}"
	return 1
}

# The disk that backs the root mount -- the one holding the squashfs. It is the
# one disk that must never be reformatted.
find_boot_disk() {
	boot_disk=""
	# /proc/mounts lines: "SOURCE TARGET TYPE OPTS 0 0"
	while read -r src tgt fstype rest; do
		if [ "${tgt}" = "${rootmnt}" ] || [ "${tgt}" = "/" ]; then
			case "${src}" in
				/dev/*)
					name="${src#/dev/}"
					# strip a trailing partition number
					case "${name}" in
						mmcblk[0-9]p[0-9] | nvme[0-9]n[0-9]p[0-9]) boot_disk="${name%p[0-9]}" ;;
						sd[a-z][0-9] | hd[a-z][0-9] | vd[a-z][0-9]) boot_disk="${name%[0-9]}" ;;
						*) boot_disk="${name}" ;;
					esac
					break
					;;
			esac
		fi
	done < /proc/mounts
}

# Is $1 a *partition* we may use or inspect as the overlay upper?
#
# The name is always a partition, so the checks are:
#   * it is a partition at all (not a whole disk, not a pseudo-device)
#   * it does not live on the boot disk -- a stale ARMBIAN_OVL label on the
#     boot partition must never be picked up as the overlay
#   * it is not one of the eMMC/NVMe reserved areas (mmcblk0boot0/boot1/rpmb),
#     which are small, fixed-size and not partition-table managed
is_usable_partition() {
	is_whole_disk "$1" && return 1
	case "$1" in
		ram[0-9]* | zram[0-9]* | dm-[0-9]* | md[0-9]* | loop[0-9]* | sr[0-9]*) return 1 ;;
		mmcblk[0-9]boot[0-9] | mmcblk[0-9]rpmb) return 1 ;;
	esac
	# Which disk does it live on? A partition on the boot disk is off limits:
	# a stale ARMBIAN_OVL label there must never be picked up as the overlay.
	_part_parent="$(partition_parent "$1")"
	if [ -n "${boot_disk}" ] && [ "${_part_parent}" = "${boot_disk}" ]; then
		return 1
	fi
	return 0
}

# Echo the whole-disk name that partition $1 lives on.
partition_parent() {
	case "$1" in
		mmcblk[0-9]p[0-9] | nvme[0-9]n[0-9]p[0-9]) _part_parent="${1%p[0-9]}" ;;
		sd[a-z][0-9] | hd[a-z][0-9] | vd[a-z][0-9]) _part_parent="${1%[0-9]}" ;;
		*) _part_parent="$1" ;;
	esac
	echo "${_part_parent}"
}

# Claim check for a candidate partition: is it OUR overlay, provably?
# Read-only. Mounts the partition temporarily, verifies the marker, unmounts.
# Returns 0 only on a verified match. A partition that is not ext4, cannot be
# mounted, or has a missing/invalid marker returns 1 -- it is then treated as
# foreign and never initialized.
claim_existing_overlay() {
	part="$1"
	[ -b "${part}" ] || return 1

	# The label is a cheap first filter: if it is not even our label there is
	# nothing to verify. It is NOT the authorization -- only the marker is.
	if [ "$(probe_label "${part}" 2> /dev/null)" != "${overlay_label}" ]; then
		return 1
	fi

	fs_uuid="$(probe_uuid "${part}" 2> /dev/null)"
	[ -n "${fs_uuid}" ] || return 1

	mkdir -p /run/overlay-claim
	if ! mount -t ext4 -o ro,noload "${part}" /run/overlay-claim 2> /dev/null; then
		# noload rejects a dirty journal; retry without it so a board that was
		# power-cycled mid-write can still be reclaimed read-only.
		if ! mount -t ext4 -o ro "${part}" /run/overlay-claim 2> /dev/null; then
			umount /run/overlay-claim 2> /dev/null || true
			return 1
		fi
	fi

	verified="no"
	if verify_overlay_marker /run/overlay-claim "${fs_uuid}"; then
		verified="yes"
	fi
	umount /run/overlay-claim 2> /dev/null || true

	[ "${verified}" = "yes" ] || return 1
	return 0
}
# Claim whole disk $1 for the overlay if it already carries our marker.
# Echoes the partition device, or nothing.
#
# Deliberately non-destructive: this script runs before the system is up and
# must never format anything. The disk is prepared exactly once, by
# armbian-squashfs-overlay-setup on first boot, with the operator's consent.
claim_named_disk() {
	disk="$1"
	if [ -n "${boot_disk}" ] && [ "${disk##*/}" = "${boot_disk}" ]; then
		warn "${disk} is the boot disk; refusing to use it for the overlay"
		return 1
	fi
	candidate="${disk}$(partition_suffix "${disk}")${overlay_part}"
	if claim_existing_overlay "${candidate}"; then
		echo "${candidate}"
		return 0
	fi
	return 1
}



main() {
	# Defaults; overridden by the kernel command line below.
	overlay_label="ARMBIAN_OVL"
	overlay_disk=""
	overlay_part="1"
	overlay_timeout="20"
	overlay_size=""
	overlay_mount="/var/lib/armbian/overlay"
	overlay_fallback_disk="/dev/sda"

	# The image records its build-time defaults; the kernel command line wins.
	#
	# The file is KEY=value, so the line is split on the first '=' explicitly.
	# `read -r key val` does NOT work here: with no whitespace in the line it
	# puts the entire "KEY=value" into $key and leaves $val empty, so every
	# lookup below silently misses and the build-time defaults are ignored.
	if [ -r "${rootmnt}/boot/armbian/overlay.env" ]; then
		while read -r line; do
			# Skip comments and blank lines (both have no '=' to split on).
			case "${line}" in
				'' | \#*) continue ;;
			esac
			key="${line%%=*}"
			val="${line#*=}"
			[ "${key}" = "${line}" ] && continue # no '=' on this line
			case "${key}" in
				SQUASHFS_OVERLAY_LABEL) [ -n "${val}" ] && overlay_label="${val}" ;;
				SQUASHFS_OVERLAY_DISK) [ -n "${val}" ] && overlay_disk="${val}" ;;
				SQUASHFS_OVERLAY_PART) [ -n "${val}" ] && overlay_part="${val}" ;;
				SQUASHFS_OVERLAY_SIZE) [ -n "${val}" ] && overlay_size="${val}" ;;
				SQUASHFS_OVERLAY_TIMEOUT) [ -n "${val}" ] && overlay_timeout="${val}" ;;
				SQUASHFS_OVERLAY_FALLBACK_DISK) [ -n "${val}" ] && overlay_fallback_disk="${val}" ;;
			esac
		done < "${rootmnt}/boot/armbian/overlay.env"
	fi

	for x in $(cat /proc/cmdline); do
		case "${x}" in
			squashfs_overlay_label=*) overlay_label="${x#*=}" ;;
			squashfs_overlay_disk=*) overlay_disk="${x#*=}" ;;
			squashfs_overlay_part=*) overlay_part="${x#*=}" ;;
			squashfs_overlay_timeout=*) overlay_timeout="${x#*=}" ;;
			squashfs_overlay_fallback_disk=*) overlay_fallback_disk="${x#*=}" ;;
		esac
	done

	# Only activate when asked. Without this the image boots the squashfs
	# read-only, exactly as it would without the extension.
	armbian_overlay="no"
	for x in $(cat /proc/cmdline); do
		case "${x}" in
			armbian_overlay=1 | armbian_overlay=yes) armbian_overlay="yes" ;;
		esac
	done
	if [ "${armbian_overlay}" != "yes" ]; then
		log "armbian_overlay not requested"
		fallback_to_writable_underlay
		return 0
	fi

	find_boot_disk
	[ -n "${boot_disk}" ] && log "boot disk is ${boot_disk} (holds the squashfs; never touched)"

	squashfs="${rootmnt}/boot/armbian/rootfs.squashfs"
	if [ ! -r "${squashfs}" ]; then
		warn "no ${squashfs}"
		fallback_to_writable_underlay
		return 0
	fi

	# --- pick the overlay filesystem -------------------------------------
	# Claim-only: a filesystem counts as OURS only when it carries a valid
	# marker (magic + version + its own UUID). This script never formats a disk
	# -- that happens once, on first boot, in armbian-squashfs-overlay-setup,
	# after the operator picks the disk and confirms the warning. Anything that
	# is not already ours is left completely alone and the system falls back to
	# a writable ext4 root.
	overlay_part_dev=""

	# 1. The disk recorded by the first-boot setup.
	if [ -n "${overlay_disk}" ]; then
		candidate="${overlay_disk}$(partition_suffix "${overlay_disk}")${overlay_part}"
		# SATA/USB can enumerate after local-bottom runs; give it a moment.
		waited=0
		while [ ! -b "${candidate}" ] && [ "${waited}" -lt "${overlay_timeout}" ]; do
			sleep 1
			waited=$((waited + 1))
		done
		overlay_part_dev="$(claim_named_disk "${overlay_disk}" || true)"
		if [ -z "${overlay_part_dev}" ]; then
			warn "${overlay_disk} carries no valid overlay marker; run the first-boot setup"
		fi
	fi

	# 2. Any partition that already carries our marker.
	if [ -z "${overlay_part_dev}" ]; then
		for entry in /sys/class/block/*; do
			[ -d "${entry}" ] || continue
			name="${entry##*/}"
			# Partitions only, never the boot disk, never a reserved/virtual
			# device: a stale ARMBIAN_OVL label on the boot partition must not
			# be mistaken for a previously-initialized overlay.
			is_usable_partition "${name}" || continue
			dev="/dev/${name}"
			[ -b "${dev}" ] || continue
			if claim_existing_overlay "${dev}"; then
				overlay_part_dev="${dev}"
				log "found a claimed overlay filesystem ${dev} (marker verified)"
				break
			fi
		done
	fi

	# 3. Single-slot fallback by name. On this board the M.2/NVMe-class disk
	#    enumerates as /dev/sda (a SATA port-multiplier setup would expose more
	#    disks and is not handled here). Still claim-only: the boot disk is
	#    refused and a disk without our marker is ignored.
	if [ -z "${overlay_part_dev}" ] && [ -b "${overlay_fallback_disk}" ]; then
		overlay_part_dev="$(claim_named_disk "${overlay_fallback_disk}" || true)"
	fi

	if [ -z "${overlay_part_dev}" ] || [ ! -b "${overlay_part_dev}" ]; then
		warn "no usable overlay filesystem"
		fallback_to_writable_underlay
		return 0
	fi

	# --- mount the upper --------------------------------------------------
	mkdir -p /run/overlay-upper
	if ! mount -t ext4 -o rw,noatime "${overlay_part_dev}" /run/overlay-upper; then
		warn "could not mount ${overlay_part_dev}"
		fallback_to_writable_underlay
		return 0
	fi
	mkdir -p /run/overlay-upper/upper /run/overlay-upper/work /run/overlay-upper/state

	# --- mount the squashfs lower ----------------------------------------
	# klibc's mount has no `-o loop`, so attach the loop device explicitly.
	mkdir -p /run/lower
	loopdev=""
	for n in 0 1 2 3 4 5 6 7; do
		if losetup "/dev/loop${n}" "${squashfs}" 2> /dev/null; then
			loopdev="/dev/loop${n}"
			break
		fi
	done
	if [ -n "${loopdev}" ]; then
		if ! mount -t squashfs -r "${loopdev}" /run/lower; then
			warn "could not mount the squashfs on ${loopdev}"
			losetup -d "${loopdev}" 2> /dev/null || true
			umount /run/overlay-upper 2> /dev/null || true
			fallback_to_writable_underlay
			return 0
		fi
	else
		# No free loop device: fall back to using the already-mounted underlay
		# as the lower. The overlay still works, it just is not read-only.
		warn "no free loop device; using the underlay as the overlay lower"
		mkdir -p /run/underlay
		mount -o bind "${rootmnt}" /run/underlay || {
			warn "could not bind the underlay"
			umount /run/overlay-upper 2> /dev/null || true
			fallback_to_writable_underlay
			return 0
		}
	fi

	# --- keep /boot on the real ext4 partition -----------------------------
	# u-boot loads Image, uInitrd, dtb/ and armbianEnv.txt straight from this
	# partition, but the overlay would otherwise present the /boot that was
	# packed into the squashfs at build time. Anything written to /boot in the
	# running system -- a kernel or initramfs from apt, the randomised MAC --
	# would land in the upper and never be seen by u-boot: updates would
	# silently not take effect.
	#
	# Bind the underlay's /boot over the overlay's, so /boot is always the one
	# filesystem u-boot reads. The bind has a different st_dev, so run-init's
	# nuke_dir() leaves it alone and the move to the new root keeps it.
	# Failure here is not fatal: the system still boots, it just keeps the
	# split /boot, so warn and continue.
	mkdir -p /run/underlay-root
	if mount -o bind "${rootmnt}" /run/underlay-root 2> /dev/null; then
		underlay_root_bound="yes"
	else
		underlay_root_bound="no"
		warn "could not bind the underlay; /boot will not be shared with u-boot"
	fi

	# --- stack it ---------------------------------------------------------
	lower_path="/run/lower"
	[ -n "${loopdev}" ] || lower_path="/run/underlay"

	log "stacking overlayfs: lower=${lower_path} upper=${overlay_part_dev}"
	if ! mount -t overlay \
		-o "lowerdir=${lower_path},upperdir=/run/overlay-upper/upper,workdir=/run/overlay-upper/work" \
		overlay "${rootmnt}"; then
		warn "overlayfs mount failed"
		[ -n "${loopdev}" ] && losetup -d "${loopdev}" 2> /dev/null
		umount /run/lower 2> /dev/null || true
		umount /run/underlay 2> /dev/null || true
		umount /run/overlay-upper 2> /dev/null || true
		fallback_to_writable_underlay
		return 0
	fi

	# Put the real /boot back on top, now that the overlay owns ${rootmnt}.
	if [ "${underlay_root_bound}" = "yes" ]; then
		if mount -o bind /run/underlay-root/boot "${rootmnt}/boot" 2> /dev/null; then
			log "/boot is the ext4 partition (u-boot reads the same files)"
		else
			warn "could not bind the underlay /boot; kernel updates will not reach u-boot"
		fi
	fi

	# Diagnostics for the running system. Written into the upper so they
	# survive; /init's `mount -o move /run ${rootmnt}/run` relocates this to
	# /run/overlay-upper/state/overlay.info in the booted system.
	{
		echo "overlay_device=${overlay_part_dev}"
		echo "overlay_disk=${overlay_disk:-auto}"
		echo "overlay_label=${overlay_label}"
		echo "overlay_part=${overlay_part}"
		echo "squashfs=${squashfs}"
		echo "lower=${lower_path}"
	} > /run/overlay-upper/state/overlay.info 2> /dev/null || true

	# A marker inside the merged root, so userspace can tell it is on an
	# overlay without parsing /proc/mounts.
	mkdir -p "${rootmnt}/var/lib/armbian/overlay"
	echo "squashfs+overlayfs" > "${rootmnt}/var/lib/armbian/overlay/mode" 2> /dev/null || true

	# armbian-resize-filesystem resolves / through findmnt, which reports the
	# pseudo-filesystem `overlay`, so it cannot find a partition to grow and
	# ends up running `resize2fs overlay`. Its own opt-out is /root/.no_rootfs_resize:
	# use it, so the service disables itself cleanly instead of logging a failure.
	# Nothing is lost -- the underlay stays image-sized by design, writes land on
	# the external disk.
	mkdir -p "${rootmnt}/root" 2> /dev/null || true
	touch "${rootmnt}/root/.no_rootfs_resize" 2> /dev/null || true

	log "root is now SquashFS + OverlayFS (upper on ${overlay_part_dev})"
	return 0
}

# Leave the board bootable AND usable when the stack cannot be built.
#
# initramfs-tools mounts the root read-only unless the kernel command line says
# `rw` (init: `export readonly=y`; scripts/local then passes -r to mount). A
# stock Armbian image is then made writable by systemd-remount-fs, which
# remounts / according to the / entry in /etc/fstab -- and this image has no
# such entry, because the overlay owns /. Without an explicit remount here the
# root stays read-only for the whole session, and Armbian's first-boot services
# (armbian-resize-filesystem, armbian-firstrun, armbian-firstlogin) cannot
# write: the board drops to a bare root shell on first boot.
#
# Remounting is the whole fallback. The underlay is a normal ext4 rootfs, so a
# writable mount gives a stock Armbian image; the packed squashfs is simply
# unused until a usable external disk shows up on a later boot.
fallback_to_writable_underlay() {
	[ -n "${overlay_fallback_done}" ] && return 0
	overlay_fallback_done=1
	if mount -o remount,rw "${rootmnt}" 2> /dev/null; then
		log "root remounted read-write on the underlay (no overlay this boot)"
	else
		warn "could not remount ${rootmnt} read-write; the system stays read-only"
	fi
	return 0
}

main
