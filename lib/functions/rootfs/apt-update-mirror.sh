#!/usr/bin/env bash
#
# SPDX-License-Identifier: GPL-2.0
#
# Copyright (c) 2013-2026 Igor Pecovnik, igor@armbian.com
#
# This file is a part of the Armbian Build Framework
# https://github.com/armbian/build/

# Build-time apt mirror for the emulated chroot.
#
# Scope: ONLY the `apt-get update` that runs inside the QEMU-emulated chroot
# (arm64 target on an x86 host). That step fetches package indexes over the
# network, and from China the upstream hosts are slow enough to dominate the
# build. Nothing else is touched: git clones, tarball downloads, and the apt
# sources the finished image ships all keep their configured URLs.
#
# Mechanism: rewrite the chroot's source URIs in place, run the caller's apt
# command, put the originals back. The image is never built against the mirror,
# so it does not matter whether the mirror is reachable from the target network.
#
# Opt out with APT_UPDATE_MIRROR=none to always use the configured sources.

# Upstream host -> mirror, substituted into the `URIs:` lines the framework
# writes into ${SDCARD}/etc/apt/sources.list.d/*.sources (deb822) and *.list.
declare -g -A APT_UPDATE_MIRROR_MAP=(
	["deb.debian.org/debian"]="mirrors.tuna.tsinghua.edu.cn/debian"
	["security.debian.org"]="mirrors.tuna.tsinghua.edu.cn/debian-security"
	["archive.ubuntu.com/ubuntu"]="mirrors.tuna.tsinghua.edu.cn/ubuntu"
	["ports.ubuntu.com/ubuntu-ports"]="mirrors.tuna.tsinghua.edu.cn/ubuntu-ports"
	["apt.armbian.com"]="mirrors.tuna.tsinghua.edu.cn/armbian"
	["beta.armbian.com"]="mirrors.tuna.tsinghua.edu.cn/armbian"
)

# Collect the chroot's apt source files. Prints one path per line; prints
# nothing when the directory or the files are absent, so a caller can test the
# result with [[ -z ... ]].
function apt_update_mirror_source_files() {
	local sources_dir="${SDCARD}/etc/apt/sources.list.d"
	[[ -d "${sources_dir}" ]] || return 0
	local file
	for file in "${sources_dir}"/*.sources "${sources_dir}"/*.list; do
		[[ -f "${file}" ]] && echo "${file}"
	done
	return 0
}

# Run the caller's apt command with the chroot's sources pointed at the mirror.
#
# The runner is passed in, not hardcoded: callers differ in which one they need.
# chroot_sdcard_apt_get_update uses the cache-mounting chroot_sdcard_apt_get,
# while apt_lists_copy_from_host_to_image_and_update deliberately calls
# chroot_sdcard directly, because mounting the host's list cache would defeat
# the point of refreshing the image's own lists.
#
# Restoration is a separate statement rather than a trap: `set -e` plus a RETURN
# trap makes the exit status hard to reason about, and callers (do_with_retries)
# act on that status. So the restore is unconditional and the original status is
# returned afterwards.
#
# $1 = name of the function that runs the apt command (must already be defined),
#       the remaining arguments are passed to it verbatim.
function with_apt_update_mirror() {
	local runner="$1"
	shift
	[[ -n "${runner}" ]] || exit_with_error "apt update mirror" "no apt runner given"

	local mirror_mode="${APT_UPDATE_MIRROR:-china}"
	case "${mirror_mode}" in
		none | no | upstream | global)
			display_alert "apt update mirror" "disabled (APT_UPDATE_MIRROR=${mirror_mode})" "debug"
			"${runner}" "$@"
			return
			;;
		china) ;; # the only mirror we ship
		*)
			display_alert "apt update mirror" "unknown APT_UPDATE_MIRROR=${mirror_mode}, using configured sources" "wrn"
			"${runner}" "$@"
			return
			;;
	esac

	declare -a source_files
	mapfile -t source_files < <(apt_update_mirror_source_files)
	if [[ ${#source_files[@]} -eq 0 ]]; then
		display_alert "apt update mirror" "no apt source files found, using configured sources" "debug"
		"${runner}" "$@"
		return
	fi

	declare backup_dir
	backup_dir="$(mktemp -d)" || exit_with_error "apt update mirror" "cannot create backup dir"

	# Back everything up first, so a failure halfway through rewriting still has
	# a complete set of originals to restore.
	local file
	for file in "${source_files[@]}"; do
		cp "${file}" "${backup_dir}/$(basename "${file}")" ||
			{
				rm -rf "${backup_dir}"
				exit_with_error "apt update mirror" "cannot back up ${file}"
			}
	done

	# Substitute only the host part of a `URIs: http://HOST/path` line. The
	# scheme, suites and components are left exactly as written, so the result is
	# a valid source pointing at the same content on the mirror.
	#
	# Plain `sed -i`, NOT run_host_command_logged: that helper rejoins "$*" and
	# re-parses it through `bash -c`, so a sed expression containing spaces or
	# `|` delimiters gets word-split into separate commands and dies with 127.
	declare -a rewritten=()
	local upstream mirror
	for file in "${source_files[@]}"; do
		for upstream in "${!APT_UPDATE_MIRROR_MAP[@]}"; do
			mirror="${APT_UPDATE_MIRROR_MAP[${upstream}]}"
			if grep -q -- "${upstream}" "${file}"; then
				sed -i -e "s|${upstream}|${mirror}|g" "${file}"
				rewritten+=("$(basename "${file}"): ${upstream} -> ${mirror}")
			fi
		done
	done

	if [[ ${#rewritten[@]} -eq 0 ]]; then
		# Nothing matched: the configured sources are already local or use a host
		# we do not mirror. Run as-is rather than failing the build over it.
		display_alert "apt update mirror" "no known upstream hosts, using configured sources" "debug"
		rm -rf "${backup_dir}"
		"${runner}" "$@"
		return
	fi

	display_alert "Using build-time apt mirror" "apt-get update only; ${#rewritten[@]} source(s) rewritten" "info"
	local line
	for line in "${rewritten[@]}"; do
		display_alert "  apt update mirror" "${line}" "info"
	done

	# Capture the status before restoring, so the restore cannot mask it.
	local apt_rc=0
	"${runner}" "$@" || apt_rc=$?

	for file in "${source_files[@]}"; do
		cp "${backup_dir}/$(basename "${file}")" "${file}"
	done
	rm -rf "${backup_dir}"

	[[ "${apt_rc}" -eq 0 ]] || display_alert "apt update mirror" "apt command failed (rc=${apt_rc}), sources restored" "wrn"
	return "${apt_rc}"
}
