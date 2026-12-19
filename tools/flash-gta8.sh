#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Build and flash Nura Edge (postmarketOS) cleanly for Samsung Galaxy Tab A8
# (SM-X200/SM-X205) with UWE5622 wireless firmware and the local kernel tree.
#
# usage:
#   flash-gta8.sh build [-- <pmbootstrap install args...>]
#   flash-gta8.sh install [-- <pmbootstrap install args...>]
#   flash-gta8.sh build-kernel
#   flash-gta8.sh flash [--with-dtbo] [--no-reboot]
#   flash-gta8.sh flash-kernel [--with-dtbo] [--no-reboot]
#   flash-gta8.sh all [--with-dtbo] [--no-reboot] [-- <pmbootstrap install args...>]
#   flash-gta8.sh -h | --help
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
EXPORT_DIR="/tmp/postmarketOS-export"
FW_DIR="$ROOT/firmware/uwe5622"
TS_DIR="$ROOT/firmware/touchscreen"
AUDIO_DIR="$ROOT/firmware/audio"
FW_STAGE="$ROOT/firmware/.pkg-stage"
DTBO_IMG="$ROOT/firmware/dtbo-noop.img"
DEFAULT_USER="user"
DEFAULT_PASSWORD="147147"

trap 'rm -rf "$FW_STAGE"' EXIT

WITH_DTBO=0
NO_REBOOT=0
INSTALL_ARGS=()

usage() {
	sed -n '3,15s/^# \{0,1\}//p' "$0"
	exit "${1:-0}"
}

log() { printf '>> %s\n' "$*" >&2; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { for c; do command -v "$c" >/dev/null || die "missing tool: $c"; done; }

parse_flash_and_install_args() {
	while [ $# -gt 0 ]; do
		case $1 in
		--with-dtbo) WITH_DTBO=1 ;;
		--no-reboot) NO_REBOOT=1 ;;
		--)
			shift
			INSTALL_ARGS=("$@")
			return 0
			;;
		-h|--help) usage 0 ;;
		*) die "unknown option: $1 (pass install args after '--')" ;;
		esac
		shift
	done
}

cmd_build() {
	need pmbootstrap
	if [ ! -f "$FW_DIR/wcnmodem.bin" ]; then
		die "missing $FW_DIR/wcnmodem.bin; run $ROOT/tools/extract-firmware.sh --pull-wireless first"
	fi
	if [ ! -f "$FW_DIR/wifi_board_config.ini" ]; then
		warn "missing $FW_DIR/wifi_board_config.ini; Wi-Fi board config may fail unless staged"
	fi
	if [ ! -f "$TS_DIR/nt36523b_qc_inx_fw.bin" ]; then
		warn "missing $TS_DIR/nt36523b_qc_inx_fw.bin; Novatek touchscreen will lag or fail without firmware"
		warn "stage it via: $ROOT/tools/extract-firmware.sh --pull-touchscreen (or copy .bin to $TS_DIR/)"
	fi
	if [ ! -f "$TS_DIR/hx83102e_xy_hsd_firmware.bin" ]; then
		warn "missing $TS_DIR/hx83102e_xy_hsd_firmware.bin; Himax HX83102E touchscreen will fail without firmware"
	fi
	if [ ! -f "$AUDIO_DIR/aw882xx_pid_2013_acf.bin" ]; then
		warn "missing $AUDIO_DIR/aw882xx_pid_2013_acf.bin; speaker amplifiers will fail without ACF firmware"
	fi

	rm -rf "$FW_STAGE"
	mkdir -p "$FW_STAGE/uwe5622" "$FW_STAGE/touchscreen" "$FW_STAGE/audio"
	cp -a "$FW_DIR/." "$FW_STAGE/uwe5622/"
	if compgen -G "$TS_DIR/*.bin" >/dev/null; then
		cp -a "$TS_DIR"/*.bin "$FW_STAGE/touchscreen/"
	fi
	if compgen -G "$AUDIO_DIR/aw882xx_pid_*_acf.bin" >/dev/null; then
		cp -a "$AUDIO_DIR"/aw882xx_pid_*_acf.bin "$FW_STAGE/audio/"
	fi

	log "building firmware-samsung-gta8 from $FW_STAGE"
	pmbootstrap build firmware-samsung-gta8 --src="$FW_STAGE" --force

	log "building device-samsung-gta8"
	pmbootstrap build device-samsung-gta8 --force

	log "building linux-samsung-gta8 from $ROOT/linux"
	pmbootstrap build linux-samsung-gta8 --src="$ROOT/linux" --force

	cmd_install
}

cmd_install() {
	need pmbootstrap

	# Reset chroot mounts and stale /dev/install* loop nodes before installing.
	log "cleaning up stale pmbootstrap chroots/loop devices"
	pmbootstrap shutdown

	local -a install_cmd=(pmbootstrap install)
	local has_pw=0 has_zap=0 arg
	for arg in "${INSTALL_ARGS[@]}"; do
		case $arg in
		--password|--password=*) has_pw=1 ;;
		--zap) has_zap=1 ;;
		esac
	done
	if [ "$has_pw" = 0 ]; then
		install_cmd+=(--password "$DEFAULT_PASSWORD")
	fi
	install_cmd+=("${INSTALL_ARGS[@]}")

	local cur_user
	cur_user="$(pmbootstrap config user)"
	if [ "$cur_user" != "$DEFAULT_USER" ]; then
		log "setting pmbootstrap user from '$cur_user' to '$DEFAULT_USER'"
		pmbootstrap config user "$DEFAULT_USER"
	fi

	# Upgrade any existing rootfs chroot first so stale packages (e.g. older
	# postmarketos-base-ui) do not drop newly split dependencies like
	# systemd-logind across pmbootstrap install, and prune unwanted cellular
	# telephony apps if they were installed by an earlier build.
	local work_dir
	work_dir="$(pmbootstrap config work)"
	if [ "$has_zap" = 0 ] && [ -d "$work_dir/chroot_rootfs_samsung-gta8" ]; then
		log "upgrading existing rootfs chroot packages and pruning telephony apps"
		pmbootstrap chroot -r -- sh -c '
			set -e
			apk update
			apk upgrade --no-interactive --available
			del_pkgs=""
			for p in plasma-dialer plasma-phonebook spacebar vvmplayer; do
				if apk info -e "$p" >/dev/null 2>&1; then
					del_pkgs="$del_pkgs $p"
				fi
			done
			if [ -n "$del_pkgs" ]; then
				apk del --no-interactive $del_pkgs
			fi
			old_user="$(awk -F: '\''$3 == 10000 { print $1; exit }'\'' /etc/passwd)"
			if [ -n "$old_user" ] && [ "$old_user" != "'"$DEFAULT_USER"'" ]; then
				echo "Replacing existing UID 10000 user ($old_user) with '"$DEFAULT_USER"'"
				deluser --remove-home "$old_user"
				delgroup "$old_user" 2>/dev/null || true
			fi
		'
	fi

	log "building rootfs image (${install_cmd[*]})"
	"${install_cmd[@]}"

	log "exporting images to $EXPORT_DIR"
	pmbootstrap export

	ls -lhL "$EXPORT_DIR/samsung-gta8.img" "$EXPORT_DIR/boot.img"
}

cmd_build_kernel() {
	need pmbootstrap

	log "building linux-samsung-gta8 from $ROOT/linux"
	pmbootstrap build linux-samsung-gta8 --src="$ROOT/linux" --force

	log "upgrading linux-samsung-gta8 in device rootfs chroot"
	pmbootstrap chroot -r -- sh -c 'apk update && apk upgrade --no-interactive linux-samsung-gta8 && apk fix --no-interactive --reinstall linux-samsung-gta8'

	log "rebuilding initramfs and exporting boot.img"
	pmbootstrap initfs
	pmbootstrap export

	ls -lhL "$EXPORT_DIR/boot.img"
	strings "$(readlink -f "$EXPORT_DIR/boot.img")" | grep -m1 "Linux version " || true
}

run_heimdall() {
	local flash_rootfs=$1
	need heimdall

	if [ ! -e "$EXPORT_DIR/boot.img" ] || { [ "$flash_rootfs" = 1 ] && [ ! -e "$EXPORT_DIR/samsung-gta8.img" ]; }; then
		need pmbootstrap
		log "exporting missing images to $EXPORT_DIR"
		pmbootstrap export
	fi

	local boot_img rootfs_img=""
	boot_img="$(readlink -f "$EXPORT_DIR/boot.img")"
	[ -s "$boot_img" ] || die "missing or empty boot.img: $boot_img"

	local -a args=(flash --wait --boot "$boot_img")
	if [ "$flash_rootfs" = 1 ]; then
		rootfs_img="$(readlink -f "$EXPORT_DIR/samsung-gta8.img")"
		[ -s "$rootfs_img" ] || die "missing or empty rootfs image: $rootfs_img"
		local rootfs_size
		rootfs_size="$(stat -Lc%s "$rootfs_img")"
		if [ "$rootfs_size" -ge 4294967296 ]; then
			die "rootfs image is ${rootfs_size} bytes (>= 4 GiB); Heimdall/Odin truncates files >= 4 GiB — rebuild with deviceinfo_flash_sparse=\"true\" (./tools/flash-gta8.sh build)"
		fi
		args+=(--userdata "$rootfs_img")
	fi

	if [ "$WITH_DTBO" = 1 ]; then
		[ -s "$DTBO_IMG" ] || die "missing or empty dtbo-noop.img: $DTBO_IMG"
		args+=(--dtbo "$DTBO_IMG")
	fi

	if [ "$NO_REBOOT" = 1 ]; then
		args+=(--no-reboot)
	fi

	log "executing: heimdall ${args[*]}"
	heimdall "${args[@]}"
}

[ $# -gt 0 ] || usage 1
cmd=$1
shift

case $cmd in
build|install)
	if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
		usage 0
	fi
	if [ "${1:-}" = "--" ]; then
		shift
		INSTALL_ARGS=("$@")
	elif [ $# -gt 0 ]; then
		die "unexpected arguments for $cmd: $* (pass pmbootstrap install args after '--')"
	fi
	"cmd_$cmd"
	;;
build-kernel)
	[ $# -eq 0 ] || { [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ] && usage 0 || die "unexpected argument: $1"; }
	cmd_build_kernel
	;;
flash)
	parse_flash_and_install_args "$@"
	[ ${#INSTALL_ARGS[@]} -eq 0 ] || die "install args are not valid for flash"
	run_heimdall 1
	;;
flash-kernel)
	parse_flash_and_install_args "$@"
	[ ${#INSTALL_ARGS[@]} -eq 0 ] || die "install args are not valid for flash-kernel"
	run_heimdall 0
	;;
all)
	parse_flash_and_install_args "$@"
	cmd_build
	printf '\nPut the tablet into Samsung Download Mode and press Enter to flash...' >&2
	read -r _
	run_heimdall 1
	;;
-h|--help)
	usage 0
	;;
*)
	die "unknown subcommand: $cmd"
	;;
esac
