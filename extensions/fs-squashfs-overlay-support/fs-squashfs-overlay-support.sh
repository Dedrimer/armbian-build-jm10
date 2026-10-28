# @description SquashFS + OverlayFS root filesystem. The rootfs is packed into a read-only `/boot/armbian/rootfs.squashfs` inside the image; on first boot a prompt (running before `armbian-firstrun`) lists the disks, the operator picks one and confirms a warning, and only then is it partitioned and formatted. The initramfs then stacks an OverlayFS upper on top of the SquashFS lower at every boot. The board keeps a tiny root on eMMC/SD and every write lands on the chosen disk. Enabled automatically when `ROOTFS_TYPE=squashfs-overlay` is set in `main-config.sh`.
#
# Image layout (single ext4 partition, no separate /boot):
#   /boot/armbian/rootfs.squashfs   read-only lower, packed at build time
#   /boot/armbian/overlay.env       recorded build-time defaults (label, part, timeout)
#
# Runtime layout on the external disk (auto-detected at boot):
#   <disk>p1   ext4, label ARMBIAN_OVL, mounted at /run/overlay-upper
#   /run/overlay-upper/upper        overlay upperdir
#   /run/overlay-upper/work         overlay workdir
#   /run/overlay-upper/state        diagnostics (overlay.info)
#   /state/marker                   ownership marker (see "Safety" below)
#
# Safety -- the marker is the authorization, not the label:
#   A filesystem counts as OURS only when <upper>/state/marker exists and reads
#   "ARMBIAN_OVL_MARKER v1 uuid=<this filesystem's own UUID>". The label is only
#   a cheap pre-filter; 16 bytes of user-visible text is not proof of ownership.
#   The check is read-only (mount ro, read, umount) and runs BEFORE any write.
#
#   Nothing is ever formatted without an explicit choice. On first boot
#   armbian-squashfs-overlay-setup asks which disk may be used, prints what will
#   be destroyed, and requires the operator to type the disk name. Only then is
#   the disk partitioned, formatted and stamped with the marker.
#
#   The initramfs script is claim-only: it looks for a filesystem that already
#   carries a valid marker and never partitions, formats or wipes. A disk
#   without a marker is ignored and the boot falls back to a writable ext4 root.
#
# Boot flow (see local-bottom/squashfs-overlay.sh for why local-bottom):
#   1. the kernel boots the ext4 underlay, initramfs mounts it read-only at ${rootmnt}
#   2. mountroot() leaves ${rootmnt} holding the underlay (which carries /boot)
#   3. local-bottom stacks overlayfs: lower = squashfs (loop), upper = external disk
#   4. run-init nukes the initramfs root and bind-mounts ${rootmnt} over /
#      (it skips anything with a different st_dev, so /run/... survives)
#
# Degraded modes, in order, all of which still boot AND stay usable:
#   no external disk found              -> underlay remounted rw (stock Armbian)
#   disk has data but no valid marker   -> skipped, untouched; underlay remounted rw
#   disk was prepared by the wizard     -> claimed via its marker and used
#   no free loop device                 -> the underlay becomes the lower (writable)
#   overlay mount fails                 -> underlay remounted rw
#
# The fallback is a WRITABLE underlay on purpose. initramfs-tools mounts root
# read-only unless the kernel command line says `rw`, and a stock Armbian image
# is made writable by systemd-remount-fs from the / entry in /etc/fstab -- an
# entry this image does not have, because the overlay owns /. Left read-only,
# Armbian's first-boot services (resize, firstrun, firstlogin) cannot write and
# the board drops to a bare root shell. See fallback_to_writable_underlay().
#
# Vars:
#   SQUASHFS_COMPRESSION    zstd | xz | lzo | gzip        (default zstd)
#   SQUASHFS_OVERLAY_LABEL  ext4 label of the overlay fs    (default ARMBIAN_OVL)
#   SQUASHFS_OVERLAY_DISK   disk chosen by the first-boot prompt (written there)
#   SQUASHFS_OVERLAY_FALLBACK_DISK  tried by name when nothing is configured (default /dev/sda)
#   SQUASHFS_OVERLAY_PART   partition number to create/use   (default 1)
#   SQUASHFS_OVERLAY_SIZE   unused at build time; reserved for a size hint
#   SQUASHFS_OVERLAY_TIMEOUT seconds to wait for a disk     (default 20)

# The underlay is a real filesystem the host must mount, and the one the image
# actually contains. squashfs-overlay is a *stack*, not an mkfs target, so
# prepare_partitions must not try to run `mkfs.squashfs-overlay` -- it resolves
# ROOTFS_TYPE through this variable and uses the result for every mkfs / mount /
# fstab lookup.
declare -g ROOTFS_UNDERLAY_TYPE="ext4"

# squashfs-tools is needed on the build host to pack the lower.
function add_host_dependencies__add_squashfs_overlay_tooling() {
	display_alert "Extension: ${EXTENSION}: Adding packages to host dependencies" "squashfs-tools" "info"
	EXTRA_BUILD_DEPS+=("fs-tools::squashfs-tools")
}

function extension_prepare_config__prepare_squashfs_overlay() {
	# e2fsprogs is already in every Armbian image package list; ask for it
	# explicitly so the guarantee survives a list edit. fdisk/parted/util-linux
	# are for the first-boot overlay setup, which partitions and formats the
	# chosen disk in the real system (the initramfs no longer does any of that).
	display_alert "Extension: ${EXTENSION}: Adding extra packages to image" "e2fsprogs squashfs-tools fdisk parted util-linux" "info"
	add_packages_to_image e2fsprogs squashfs-tools fdisk parted util-linux

	if [[ -z "${SQUASHFS_COMPRESSION}" ]]; then
		declare -g SQUASHFS_COMPRESSION="zstd"
	fi
	case "${SQUASHFS_COMPRESSION}" in
		zstd | xz | lzo | gzip) ;;
		*) exit_with_error "Unknown SQUASHFS_COMPRESSION" "SQUASHFS_COMPRESSION=${SQUASHFS_COMPRESSION}" ;;
	esac

	[[ -z "${SQUASHFS_OVERLAY_LABEL}" ]] && declare -g SQUASHFS_OVERLAY_LABEL="ARMBIAN_OVL"
	# An ext4 label is at most 16 bytes and must not contain whitespace: it is
	# passed through blkid -t LABEL=... and into mke2fs -L.
	if [[ ! "${SQUASHFS_OVERLAY_LABEL}" =~ ^[A-Za-z0-9_.-]{1,16}$ ]]; then
		exit_with_error "SQUASHFS_OVERLAY_LABEL must be 1-16 chars of [A-Za-z0-9_.-]" "SQUASHFS_OVERLAY_LABEL=${SQUASHFS_OVERLAY_LABEL}"
	fi

	[[ -z "${SQUASHFS_OVERLAY_PART}" ]] && declare -g SQUASHFS_OVERLAY_PART="1"
	if ! [[ "${SQUASHFS_OVERLAY_PART}" =~ ^[0-9]+$ ]] || [[ "${SQUASHFS_OVERLAY_PART}" -lt 1 ]] || [[ "${SQUASHFS_OVERLAY_PART}" -gt 128 ]]; then
		exit_with_error "SQUASHFS_OVERLAY_PART must be an integer in 1..128" "SQUASHFS_OVERLAY_PART=${SQUASHFS_OVERLAY_PART}"
	fi

	[[ -z "${SQUASHFS_OVERLAY_TIMEOUT}" ]] && declare -g SQUASHFS_OVERLAY_TIMEOUT="20"
	if ! [[ "${SQUASHFS_OVERLAY_TIMEOUT}" =~ ^[0-9]+$ ]]; then
		exit_with_error "SQUASHFS_OVERLAY_TIMEOUT must be an integer (seconds)" "SQUASHFS_OVERLAY_TIMEOUT=${SQUASHFS_OVERLAY_TIMEOUT}"
	fi

	# The disk tried by name when auto-detection finds nothing usable. On this
	# board the single M.2/NVMe-class slot enumerates as /dev/sda; a SATA
	# port-multiplier setup exposing several disks is not supported here.
	# Overridable, and never forced: an explicit SQUASHFS_OVERLAY_DISK wins, and
	# the disk is still refused if it is the boot disk or holds a filesystem.
	[[ -z "${SQUASHFS_OVERLAY_FALLBACK_DISK}" ]] && declare -g SQUASHFS_OVERLAY_FALLBACK_DISK="/dev/sda"
	if [[ ! "${SQUASHFS_OVERLAY_FALLBACK_DISK}" =~ ^/dev/ ]]; then
		exit_with_error "SQUASHFS_OVERLAY_FALLBACK_DISK must be an absolute /dev/ path" \
			"SQUASHFS_OVERLAY_FALLBACK_DISK=${SQUASHFS_OVERLAY_FALLBACK_DISK}"
	fi

	if [[ -n "${SQUASHFS_OVERLAY_DISK}" && ! "${SQUASHFS_OVERLAY_DISK}" =~ ^/dev/ ]]; then
		exit_with_error "SQUASHFS_OVERLAY_DISK must be an absolute /dev/ path" "SQUASHFS_OVERLAY_DISK=${SQUASHFS_OVERLAY_DISK}"
	fi

	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		exit_with_error "fs-squashfs-overlay-support enabled without ROOTFS_TYPE=squashfs-overlay" "ROOTFS_TYPE=${ROOTFS_TYPE}"
	fi

	# A boot partition is not required: the squashfs lives in /boot on the same
	# ext4 partition as the rootfs, exactly like a stock single-partition image.

	EXTRA_IMAGE_SUFFIXES+=("-squashfs")
}

# The underlay partition carries the full ext4 rootfs tree AND the squashfs
# packed from it: the tree is what boots when no external disk is found, and the
# squashfs is the lower layer when one is. The framework's default overhead
# (1.30x for CLI) only covers the tree, so packing runs the partition out of
# space and mksquashfs dies with "No space left on device" after the entire
# image has already been built.
#
# Reserve room for the packed copy up front. The reserve is added before the
# framework's own multiplier, so it grows with it: the partition ends up at
# (rootfs + reserve) * 1.30, and the space left after the tree is written is
# about 1.08 * rootfs - 16 MiB. Reserving 0.6x of the rootfs therefore covers
# even a completely incompressible rootfs -- the squashfs can never be larger
# than its input -- so the pack cannot run out of space whatever the media.
function prepare_image_size__squashfs_overlay_reserve() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi

	local reserve_mib="${SQUASHFS_OVERLAY_RESERVE_MIB:-}"
	if [[ -z "${reserve_mib}" ]]; then
		reserve_mib=$((rootfs_size * 6 / 10))
		[[ "${reserve_mib}" -lt 768 ]] && reserve_mib=768
	elif ! [[ "${reserve_mib}" =~ ^[0-9]+$ ]] || [[ "${reserve_mib}" -lt 1 ]]; then
		exit_with_error "SQUASHFS_OVERLAY_RESERVE_MIB must be a positive integer" \
			"SQUASHFS_OVERLAY_RESERVE_MIB=${reserve_mib}"
	fi

	EXTRA_ROOTFS_MIB_SIZE=$((${EXTRA_ROOTFS_MIB_SIZE:-0} + reserve_mib))
	display_alert "Extension: ${EXTENSION}: reserving space for the packed rootfs" \
		"+${reserve_mib} MiB (rootfs ${rootfs_size} MiB)" "info"
	return 0
}

# Both filesystems must be usable before / exists:
#   * the squashfs lower is mounted by the initramfs, and
#   * OverlayFS must be present for the very first mount of /
# SquashFS is built in (=y) here. OverlayFS is left as the vendor's =m and is
# satisfied a different way: the module is shipped inside the initramfs and
# loaded by initramfs-tools' load_modules() (which modprobes every entry of
# /conf/modules, written to list overlay below). Verified on a real image:
# overlay.ko is in the initrd, /conf/modules lists it, and scripts/functions
# modprobes it before local-bottom runs. Declaring OVERLAY_FS in opts_y as well
# is harmless but was observed not to change the built value on this vendor
# tree, so the initramfs route is what actually guarantees availability.
#
# These are declared (not written into .config) for the same reason the JM10 DSA
# hook documents: custom_kernel_config runs after armbian_kernel_config, both
# append to the same opts_y array, and Kconfig resolves a choice to the last =y
# in file order -- so a hand-written .config entry placed earlier would lose.
function custom_kernel_config__squashfs_overlay_builtin_fs() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi
	display_alert "fs-squashfs-overlay-support" "Forcing built-in SquashFS + OverlayFS" "info"
	# shellcheck disable=SC2034 # read by armbian_kernel_config_apply_opts_from_arrays
	opts_y+=(
		"SQUASHFS"
		"SQUASHFS_ZSTD"
		"OVERLAY_FS"
		# The underlay partition holding /boot/armbian/rootfs.squashfs.
		"EXT4_FS"
	)
}

# The initramfs must be able to talk to external storage before / exists, and it
# must be able to format it. MODULES=most guesses from dependency probing and
# misses both, so the list is written explicitly. This file is also what
# /etc/initramfs-tools/modules in the image would be, so an update-initramfs run
# on the target keeps working.
function pre_customize_image__squashfs_overlay_initramfs_modules() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi
	display_alert "Extension: ${EXTENSION}: Pinning initramfs modules" "squashfs overlay ext4 + storage" "info"
	cat > "${SDCARD}/etc/initramfs-tools/modules" <<- 'EOF'
		# fs-squashfs-overlay-support: modules required before / can be mounted.
		# The stack itself -- both must be present, neither can be a module.
		squashfs
		overlay
		# The underlay partition that carries /boot/armbian/rootfs.squashfs.
		ext4
		# External storage: mSATA/SATA behind AHCI, NVMe, USB disks and UAS.
		ahci
		ata_piix
		nvme
		usb-storage
		uas
		# A whole disk with no partition table is still usable as the upper.
		loop
	EOF
	return 0
}

# Install the boot-time script and the initramfs-tools hook that pulls in
# mke2fs/fdisk/losetup/blkid. Both must be in place before update_initramfs()
# runs (which create_image_from_sdcard_rootfs does via pre_update_initramfs).
function pre_customize_image__install_squashfs_overlay_initramfs() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi

	local script_src="${EXTENSION_DIR}/local-bottom/squashfs-overlay.sh"
	[[ -f "${script_src}" ]] || exit_with_error "Missing initramfs script" "${script_src}"

	local script_dst="${SDCARD}/etc/initramfs-tools/scripts/local-bottom/squashfs-overlay.sh"
	mkdir -p "$(dirname "${script_dst}")"
	run_host_command_logged install -m 0755 "${script_src}" "${script_dst}"

	local hook_src="${EXTENSION_DIR}/initramfs-hook/squashfs-overlay-tools"
	local hook_dst="${SDCARD}/etc/initramfs-tools/hooks/squashfs-overlay-tools"
	if [[ -f "${hook_src}" ]]; then
		mkdir -p "$(dirname "${hook_dst}")"
		run_host_command_logged install -m 0755 "${hook_src}" "${hook_dst}"
	fi

	display_alert "Extension: ${EXTENSION}: Installed initramfs pieces" "local-bottom script + losetup/blkid hook" "info"
	return 0
}

# Install the first-boot setup that asks the operator which disk may be used.
#
# This is the ONLY place a disk is ever partitioned and formatted. The initramfs
# script only claims a filesystem that already carries our marker, so nothing
# destructive can happen without this prompt having been answered.
#
# The unit runs Before=armbian-firstrun.service: the choice (and the reboot it
# offers) happens before Armbian starts writing first-boot state to the root.
function pre_customize_image__install_squashfs_overlay_setup() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi

	local src_dir="${EXTENSION_DIR}/setup"
	local script_src="${src_dir}/armbian-squashfs-overlay-setup"
	local unit_src="${src_dir}/armbian-squashfs-overlay-setup.service"
	[[ -f "${script_src}" ]] || exit_with_error "Missing first-boot setup script" "${script_src}"
	[[ -f "${unit_src}" ]] || exit_with_error "Missing first-boot setup unit" "${unit_src}"

	run_host_command_logged install -m 0755 "${script_src}" "${SDCARD}/usr/lib/armbian/armbian-squashfs-overlay-setup"
	run_host_command_logged install -m 0644 "${unit_src}" "${SDCARD}/lib/systemd/system/armbian-squashfs-overlay-setup.service"

	chroot_sdcard systemctl enable armbian-squashfs-overlay-setup.service
	display_alert "Extension: ${EXTENSION}: Installed first-boot overlay setup" "prompts before armbian-firstrun" "info"
	return 0
}

# Boot-correct the image, then pack the rootfs into a squashfs.
#
# Both steps run in pre_umount_final_image, while the image is still mounted at
# ${MOUNT} and BEFORE the archive is built, so the corrected files land both on
# the ext4 partition (where u-boot reads armbianEnv.txt) and inside the squashfs.
#
# Doing the patching in post_umount_final_image instead only rewrites ${SDCARD},
# the build-time source directory, which is never copied into the image again:
# the produced image kept the untouched fstab and had no armbian_overlay=1, so
# the stack would never have been entered at boot.
#
# The squashfs is built from the mounted image, not from ${SDCARD}, so that
# everything the image stage produced is inside it: the kernel and dtb under
# /boot, the initrd, boot.scr/armbianEnv.txt, the corrected /etc/fstab, and the
# whole rootfs rsynced in by create_image_from_sdcard_rootfs. Pseudo-filesystems
# are excluded the same way image-output-iso.sh does, so their mount points
# survive as empty directories.
function pre_umount_final_image__squashfs_overlay_pack() {
	if [[ "${ROOTFS_TYPE}" != "squashfs-overlay" ]]; then
		return 0
	fi

	# The root is the overlay stack, not this filesystem: an active fstab entry
	# would have systemd remount / per its options against the underlying ext4.
	# The initramfs mounts the underlay and stacks the overlay before systemd
	# starts, so nothing needs the entry.
	#
	# Plain `sed -i`, not run_host_command_logged: that helper rejoins "$*" and
	# re-parses it through `bash -c`, which splits an unquoted s|...|...|g
	# expression on its `|` delimiters.
	local fstab="${MOUNT}/etc/fstab"
	if [[ -f "${fstab}" ]]; then
		display_alert "Extension: ${EXTENSION}: Neutralizing root fstab entry" "/etc/fstab" "info"
		sed -i -e 's|^[^#[:space:]][^[:space:]]*[[:space:]]/[[:space:]].*|# / is a SquashFS+OverlayFS root, mounted by the initramfs|' "${fstab}"
	fi

	# rootfstype names the underlay, not the stack: the initramfs mounts the
	# underlay to reach /boot, and the overlay is stacked afterwards in
	# local-bottom. prepare_partitions already wrote the resolved value; this is
	# a belt-and-braces rewrite in case an earlier stage wrote the raw stack
	# name, which is not a mountable filesystem.
	local env_file="${MOUNT}/boot/armbianEnv.txt"
	if [[ ! -f "${env_file}" ]]; then
		exit_with_error "fs-squashfs-overlay-support: no armbianEnv.txt in the image" "${MOUNT}/boot"
	fi

	display_alert "Extension: ${EXTENSION}: Setting squashfs-overlay boot args" "armbianEnv.txt" "info"
	if grep -q '^rootfstype=' "${env_file}"; then
		sed -i -e "s|^rootfstype=.*|rootfstype=${ROOTFS_UNDERLAY_TYPE}|" "${env_file}"
	else
		echo "rootfstype=${ROOTFS_UNDERLAY_TYPE}" >> "${env_file}"
	fi

	# armbian_overlay=1 is the initramfs script's opt-in. Without it the image
	# boots exactly like a stock one, off the read-only underlay, and the packed
	# squashfs is never used.
	if ! grep -q '^extraargs=' "${env_file}"; then
		echo "extraargs=armbian_overlay=1" >> "${env_file}"
	elif ! grep -q 'armbian_overlay=1' "${env_file}"; then
		sed -i -e 's|^extraargs=|extraargs=armbian_overlay=1 |' "${env_file}"
	fi

	local squashfs_dir="${MOUNT}/boot/armbian"
	run_host_command_logged mkdir -p "${squashfs_dir}"

	# Record build-time defaults. The initramfs script reads these as a fallback
	# under the kernel command line, so editing armbianEnv.txt cannot desync the
	# image from what it actually contains.
	#
	# NOT a <<- heredoc: `<<-` strips leading *tabs* only, and any surviving
	# leading whitespace would break the parser. Written flush-left, and each
	# line is split on the first '=' -- `read -r key val` would put the whole
	# "KEY=value" into $key and leave $val empty, silently dropping every
	# default. Comment lines carry no '=' and are skipped.
	{
		echo "# Generated by fs-squashfs-overlay-support at image build time."
		echo "# The local-bottom script reads these; kernel command line overrides win."
		echo "SQUASHFS_OVERLAY_LABEL=${SQUASHFS_OVERLAY_LABEL}"
		echo "SQUASHFS_OVERLAY_DISK=${SQUASHFS_OVERLAY_DISK:-}"
		echo "SQUASHFS_OVERLAY_FALLBACK_DISK=${SQUASHFS_OVERLAY_FALLBACK_DISK}"
		echo "SQUASHFS_OVERLAY_PART=${SQUASHFS_OVERLAY_PART}"
		echo "SQUASHFS_OVERLAY_SIZE=${SQUASHFS_OVERLAY_SIZE:-}"
		echo "SQUASHFS_OVERLAY_TIMEOUT=${SQUASHFS_OVERLAY_TIMEOUT}"
		echo "SQUASHFS_OVERLAY_MOUNT=/var/lib/armbian/overlay"
	} > "${squashfs_dir}/overlay.env"

	display_alert "Extension: ${EXTENSION}: Packing rootfs squashfs (${SQUASHFS_COMPRESSION})" "boot/armbian/rootfs.squashfs" "info"

	# The output is written straight into the tree being walked, and excluded
	# from the archive by the `boot/armbian/rootfs.squashfs` pattern below, so
	# mksquashfs cannot archive a growing copy of itself. Verified on a real
	# build: the finished archive contains 0 entries for that path.
	declare -a cmd
	cmd=(mksquashfs "${MOUNT}" "${squashfs_dir}/rootfs.squashfs"
		-noappend -comp "${SQUASHFS_COMPRESSION}" -no-progress -wildcards
		-e "proc/*" "sys/*" "dev/*" "run/*" "tmp/*" "var/tmp/*"
		"boot/armbian/rootfs.squashfs"
		"var/lib/armbian/overlay/*")
	declare squashfs_rc=0
	run_host_command_logged "${cmd[*]@Q}" || squashfs_rc=$?
	if [[ "${squashfs_rc}" -ne 0 ]]; then
		rm -f "${squashfs_dir}/rootfs.squashfs"
		exit_with_error "fs-squashfs-overlay-support: mksquashfs failed (exit ${squashfs_rc})"
	fi

	# Sanity: the archive must not contain itself, and it must be readable.
	if unsquashfs -ll "${squashfs_dir}/rootfs.squashfs" 2> /dev/null | grep -q "boot/armbian/rootfs.squashfs"; then
		exit_with_error "fs-squashfs-overlay-support: the squashfs archived itself" "check the exclude patterns"
	fi
	display_alert "Extension: ${EXTENSION}: Rootfs squashfs ready" "$(du -h "${squashfs_dir}/rootfs.squashfs" | cut -f1)" "ext"
	return 0
}
