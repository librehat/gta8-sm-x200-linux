#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Regenerate the (untracked) firmware/ reference files for the SM-X200/X205.
#
# Raw partition images are read from firmware/backups/ (git-ignored):
#   boot-device-backup.img      stock boot partition      (header only)
#   recovery-device-backup.img  recovery partition        (DT table with base SoC DT)
#   dtbo-device-backup.img      stock dtbo partition      (5-entry DT table)
#   device_live-raw.dtb         /sys/firmware/fdt as handed over by LK (optional)
#
# They can be populated with --pull (adb root shell, e.g. OrangeFox recovery)
# or --ap (Samsung AP_*.tar.md5 firmware package; no live FDT in that case).
#
# Generated in firmware/:
#   boot_header.bin, recovery_header.bin   first 64 KiB of each image
#   stock_dtb.img                          recovery DT table (base SoC DT)
#   stock_dtbo.img                         dtbo DT table without AVB footer
#   extracted_dtb/, extracted_dtbo/        dt_<n>_id_0x<id>.{dtb,dts} per entry
#   downstream_base.dts                    base SoC DT (extracted_dtb entry 0)
#   downstream_overlay.dts                 board overlay (dtbo entry --dtbo-idx)
#   downstream.dts                         base + overlay, concatenated
#   device_live.{dtb,dts}                  live FDT, device identifiers masked
#   dtbo-noop.img                          tools/dtbo-noop.dts as flashable dtbo
#
#   uwe5622/                               --ap or --pull-wireless: wcnmodem.bin & INIs
#   touchscreen/                           --ap or --pull-touchscreen: nt36523b*.bin, hx83102e*.bin, focaltech_ts_fw_*.bin
#   audio/                                 --ap or --pull-audio: aw882xx_pid_*_acf.bin
#
# usage: extract-firmware.sh [--pull | --ap AP_*.tar.md5]
#                            [--pull-wireless] [--pull-touchscreen] [--pull-audio]
#                            [--force] [--in DIR] [--out DIR]
#                            [--dtbo-idx N] [--no-scrub]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
IN="$ROOT/firmware/backups"
OUT="$ROOT/firmware"
NOOP_DTS="$HERE/dtbo-noop.dts"

# Normal boot selects stock DTBO index 4 (id 0x1100); see firmware/boot_img_info.txt.
DTBO_IDX=4
DTBO_PART_SIZE=8388608
# Fixed salt keeps dtbo-noop.img reproducible (only the avbtool release string
# embedded in the vbmeta header varies between avbtool versions).
NOOP_SALT=a087e9a3effdab5240800ccfa64a5043de5b89479875b1c1f145ddbf294d822b
HEADER_BYTES=65536

PULL=0 PULL_WIRELESS=0 PULL_TOUCHSCREEN=0 PULL_AUDIO=0 AP="" FORCE=0 SCRUB=1

usage() { sed -n '3,32s/^# \{0,1\}//p' "$0"; exit "${1:-0}"; }
log() { printf '>> %s\n' "$*" >&2; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
need() { for c; do command -v "$c" >/dev/null || die "missing tool: $c"; done; }

while [ $# -gt 0 ]; do
	case $1 in
	--pull) PULL=1 ;;
	--pull-wireless) PULL_WIRELESS=1 ;;
	--pull-touchscreen) PULL_TOUCHSCREEN=1 ;;
	--pull-audio) PULL_AUDIO=1 ;;
	--ap) AP=${2:?--ap needs a file}; shift ;;
	--force) FORCE=1 ;;
	--in) IN=${2:?}; shift ;;
	--out) OUT=${2:?}; shift ;;
	--dtbo-idx) DTBO_IDX=${2:?}; shift ;;
	--no-scrub) SCRUB=0 ;;
	-h|--help) usage 0 ;;
	*) usage 1 ;;
	esac
	shift
done
[ "$PULL" = 1 ] && [ -n "$AP" ] && die "--pull and --ap are mutually exclusive"

need dtc fdtget mkdtboimg avbtool unpack_bootimg python3 xxd

BOOT="$IN/boot-device-backup.img"
RECOVERY="$IN/recovery-device-backup.img"
DTBO="$IN/dtbo-device-backup.img"
LIVE="$IN/device_live-raw.dtb"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Never clobber existing dumps: once a custom boot/dtbo is flashed, a fresh
# pull would replace the only copy of the stock image. Missing files are still
# fetched, so e.g. a recovery dump can be added next to existing backups.
skip() {
	[ "$FORCE" = 0 ] && [ -e "$1" ] && { log "keeping existing $1"; return 0; }
	return 1
}

pull_adb() {
	need adb
	[ "$(adb shell id -u | tr -d '\r')" = 0 ] ||
		die "adb shell is not root; boot into OrangeFox/TWRP recovery first"
	mkdir -p "$IN"
	local p dev dst want got
	for p in boot recovery dtbo; do
		dev=/dev/block/by-name/$p dst="$IN/$p-device-backup.img"
		skip "$dst" && continue
		log "pulling $dev"
		adb exec-out cat "$dev" >"$TMP/$p.img"
		want=$(adb shell blockdev --getsize64 "$dev" | tr -d '\r')
		got=$(stat -c %s "$TMP/$p.img")
		[ "$want" = "$got" ] || die "$p: pulled $got bytes, partition is $want"
		mv "$TMP/$p.img" "$dst"
	done
	if ! skip "$LIVE"; then
		log "pulling /sys/firmware/fdt"
		adb exec-out cat /sys/firmware/fdt >"$TMP/live.dtb"
		mv "$TMP/live.dtb" "$LIVE"
	fi
}

unpack_ap() {
	need tar
	[ -f "$AP" ] || die "$AP not found"
	mkdir -p "$IN"
	local members p dst
	members=$(tar -tf "$AP")
	for p in boot recovery dtbo; do
		dst="$IN/$p-device-backup.img"
		skip "$dst" && continue
		if grep -qxF "$p.img.lz4" <<<"$members"; then
			need lz4
			log "unpacking $p.img.lz4 from $(basename "$AP")"
			tar -xOf "$AP" "$p.img.lz4" | lz4 -dc >"$TMP/$p.img"
		elif grep -qxF "$p.img" <<<"$members"; then
			log "unpacking $p.img from $(basename "$AP")"
			tar -xOf "$AP" "$p.img" >"$TMP/$p.img"
		else
			die "$p.img[.lz4] not found in $(basename "$AP")"
		fi
		mv "$TMP/$p.img" "$dst"
	done
	warn "AP packages carry no live FDT; device_live.* comes from $LIVE if present"
	unpack_ap_firmware "$members"
}

unpack_ap_firmware() {
	local members=$1 wdir="$OUT/uwe5622" tdir="$OUT/touchscreen" adir="$OUT/audio"
	local dst mem
	mkdir -p "$wdir" "$tdir" "$adir"

	dst="$wdir/wcnmodem.bin"
	if ! skip "$dst"; then
		for mem in EXEC_KERNEL_IMAGE.bin.lz4 EXEC_KERNEL_IMAGE.bin wcnmodem.bin.lz4 wcnmodem.bin; do
			if grep -qxF "$mem" <<<"$members"; then
				log "unpacking $mem from $(basename "$AP") -> uwe5622/wcnmodem.bin"
				if [[ "$mem" == *.lz4 ]]; then
					need lz4
					tar -xOf "$AP" "$mem" | lz4 -dc >"$TMP/wcnmodem.bin"
				else
					tar -xOf "$AP" "$mem" >"$TMP/wcnmodem.bin"
				fi
				mv "$TMP/wcnmodem.bin" "$dst"
				break
			fi
		done
		[ -f "$dst" ] || warn "EXEC_KERNEL_IMAGE.bin/wcnmodem.bin not found in $(basename "$AP")"
	fi

	if [ "$FORCE" = 0 ] && [ -f "$wdir/wifi_board_config.ini" ] &&
		compgen -G "$tdir/*.bin" >/dev/null &&
		compgen -G "$adir/aw882xx_pid_*_acf.bin" >/dev/null; then
		log "keeping existing wireless/touchscreen/audio firmware extracted from vendor"
		return 0
	fi

	local super_src=""
	if grep -qxF "super.img" <<<"$members"; then
		super_src="tar:$AP"
	elif grep -qxF "super.img.lz4" <<<"$members"; then
		need lz4
		log "decompressing super.img.lz4 from $(basename "$AP")"
		tar -xOf "$AP" "super.img.lz4" | lz4 -dc >"$TMP/super.img"
		super_src="file:$TMP/super.img"
	else
		warn "super.img[.lz4] not found in $(basename "$AP"); skipping vendor firmware extraction"
		return 0
	fi

	if ! command -v debugfs >/dev/null; then
		warn "debugfs not found (install e2fsprogs); skipping vendor firmware extraction from super.img"
		return 0
	fi

	log "extracting vendor partition from super.img"
	python3 - "$super_src" "$TMP/vendor.img" <<'PY'
import os, struct, sys, tarfile

src, out_path = sys.argv[1], sys.argv[2]
if src.startswith("tar:"):
    ap_path = src[4:]
    with tarfile.open(ap_path, "r") as t:
        base = t.getmember("super.img").offset_data
    img_path = ap_path
else:
    base = 0
    img_path = src[5:]

with open(img_path, "rb") as f:
    f.seek(base)
    magic, maj, min_, fh_sz, ch_sz, blk_sz, tot_blks, tot_chunks, _ = struct.unpack(
        "<IHHHHIIII", f.read(28)
    )
    if magic != 0xED26FF3A:
        raise SystemExit(f"super.img is not an Android sparse image (magic={magic:#x})")
    f.seek(base + fh_sz)
    chunks = []
    out_off = 0
    for _ in range(tot_chunks):
        ctype, _, cblks, tot_sz = struct.unpack("<HHII", f.read(12))
        data_sz = tot_sz - ch_sz
        file_off = f.tell()
        out_len = cblks * blk_sz
        fill_val = struct.unpack("<I", f.read(4))[0] if ctype == 0xCAC2 else 0
        chunks.append((out_off, out_len, ctype, file_off, fill_val))
        f.seek(file_off + data_sz)
        out_off += out_len

    def read_sparse(off, size):
        res = bytearray()
        end = off + size
        for co, cl, ct, fo, fv in chunks:
            if co + cl <= off:
                continue
            if co >= end:
                break
            s, e = max(off, co), min(end, co + cl)
            n = e - s
            if ct == 0xCAC1:
                f.seek(fo + (s - co))
                res.extend(f.read(n))
            elif ct == 0xCAC2:
                b = struct.pack("<I", fv)
                res.extend((b * ((n + 3) // 4))[:n])
            else:
                res.extend(b"\x00" * n)
        return bytes(res)

    geom = read_sparse(4096, 4096)
    gmagic = struct.unpack("<I", geom[:4])[0]
    if gmagic != 0x616C4467:
        raise SystemExit(f"missing LP geometry in super.img (magic={gmagic:#x})")
    meta_max_sz = struct.unpack("<I", geom[40:44])[0]
    meta = read_sparse(12288, meta_max_sz)
    mmagic, _, _, hsz = struct.unpack("<IHHI", meta[:12])
    if mmagic != 0x414C5030:
        raise SystemExit(f"missing LP metadata in super.img (magic={mmagic:#x})")
    p_off, p_cnt, p_esz = struct.unpack("<III", meta[80:92])
    e_off, e_cnt, e_esz = struct.unpack("<III", meta[92:104])

    exts = []
    for i in range(p_cnt):
        po = hsz + p_off + i * p_esz
        name = meta[po : po + 36].split(b"\x00", 1)[0].decode("ascii", "replace")
        if name == "vendor":
            _, first_ext, num_ext, _ = struct.unpack("<IIII", meta[po + 36 : po + 52])
            for j in range(num_ext):
                eo = hsz + e_off + (first_ext + j) * e_esz
                num_sec, _, tdata, _ = struct.unpack("<QIQI", meta[eo : eo + 24])
                exts.append((tdata * 512, num_sec * 512))
            break
    if not exts:
        raise SystemExit("vendor partition not found in super.img")

    with open(out_path, "wb") as out:
        for off, size in exts:
            end = off + size
            for co, cl, ct, fo, fv in chunks:
                if co + cl <= off:
                    continue
                if co >= end:
                    break
                s, e = max(off, co), min(end, co + cl)
                rem = e - s
                if ct == 0xCAC1:
                    f.seek(fo + (s - co))
                    while rem > 0:
                        buf = f.read(min(rem, 4 * 1024 * 1024))
                        out.write(buf)
                        rem -= len(buf)
                elif ct == 0xCAC2:
                    b = struct.pack("<I", fv) * 1024
                    while rem > 0:
                        n = min(rem, len(b))
                        out.write(b[:n])
                        rem -= n
                else:
                    out.seek(rem, os.SEEK_CUR)
        out.truncate(sum(sz for _, sz in exts))
PY

	python3 - "$TMP/vendor.img" "$wdir" "$tdir" "$adir" "$FORCE" <<'PY'
import fnmatch, os, subprocess, sys

vendor_img, wdir, tdir, adir, force = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1"

rules = [
    ("/etc", ["wifi_*.ini", "bt_configure_*.ini"], wdir),
    ("/etc/wifi", ["wifi_*.ini"], wdir),
    ("/etc/bluetooth", ["bt_configure_*.ini"], wdir),
    ("/firmware", ["wifi_*.ini"], wdir),
    ("/firmware", ["nt36523b*.bin", "hx83102e*.bin", "Himax*.bin", "focaltech_ts_fw_*.bin"], tdir),
    ("/firmware/tsp_novatek", ["nt36523b*.bin"], tdir),
    ("/etc/firmware", ["nt36523b*.bin", "hx83102e*.bin", "focaltech_ts_fw_*.bin"], tdir),
    ("/firmware", ["aw882xx_pid_*_acf.bin"], adir),
    ("/etc/firmware", ["aw882xx_pid_*_acf.bin"], adir),
]

dir_cache = {}
for vdir, patterns, dest_dir in rules:
    if vdir not in dir_cache:
        r = subprocess.run(["debugfs", "-R", f"ls -p {vdir}", vendor_img], capture_output=True, text=True)
        names = []
        for line in r.stdout.splitlines():
            parts = line.split("/")
            if len(parts) > 5 and parts[5] not in ("", ".", ".."):
                names.append(parts[5])
        dir_cache[vdir] = names
    for name in dir_cache[vdir]:
        if any(fnmatch.fnmatch(name, pat) for pat in patterns):
            dst = os.path.join(dest_dir, name)
            if not force and os.path.exists(dst):
                continue
            print(f">> extracting /vendor{vdir}/{name}", file=sys.stderr)
            subprocess.run(
                ["debugfs", "-R", f"dump {vdir}/{name} {dst}", vendor_img],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
PY
	rm -f "$TMP/vendor.img" "$TMP/super.img"
	log "wireless/touchscreen/audio firmware staged from $(basename "$AP")"
}

magic() { xxd -l 4 -p "$1"; }

# Split an Android DT table (or a single plain FDT) into dt_<n>_id_0x<id>.*
dump_table() {
	local img=$1 dir=$2 info i name
	rm -rf "$dir"
	mkdir -p "$dir"
	case $(magic "$img") in
	d00dfeed)
		cp "$img" "$dir/dt_0_id_0x0.dtb"
		;;
	d7b7ab1e)
		info=$(mkdtboimg dump "$img" -b "$TMP/entry")
		local -a ids
		mapfile -t ids < <(awk '$1 == "id" { print $3 }' <<<"$info")
		[ "${#ids[@]}" -gt 0 ] || die "no entries in $img"
		for i in "${!ids[@]}"; do
			name=$(printf 'dt_%d_id_0x%x' "$i" "$((16#${ids[$i]}))")
			mv "$TMP/entry.$i" "$dir/$name.dtb"
		done
		;;
	*) die "$img: neither a DT table nor an FDT" ;;
	esac
	for i in "$dir"/*.dtb; do
		dtc -q -I dtb -O dts -o "${i%.dtb}.dts" "$i"
	done
}

# Mask per-device identifiers in place (same length, so the FDT stays valid).
scrub_fdt() {
	local dtb=$1 sn
	sn=$(fdtget -t s "$dtb" / serial-number 2>/dev/null || true)
	python3 - "$dtb" "$sn" <<'PY'
import re, sys
path, sn = sys.argv[1], sys.argv[2].encode()
data = open(path, "rb").read()
for key in (rb"androidboot\.serialno=", rb"androidboot\.un=", rb"androidboot\.em\.did="):
    data = re.sub(rb"(" + key + rb")([^ \x00]+)",
                  lambda m: m.group(1) + b"X" * len(m.group(2)), data)
if sn:
    data = data.replace(sn, b"0" * len(sn))
open(path, "wb").write(data)
PY
}

header() { head -c "$HEADER_BYTES" "$1" >"$2"; }

pull_wireless() {
	need adb
	[ "$(adb shell id -u | tr -d '\r')" = 0 ] ||
		die "adb shell is not root; boot into OrangeFox/TWRP recovery first"
	local wdir="$OUT/uwe5622" dev="/dev/block/by-name/wcnmodem" dst want got f path
	mkdir -p "$wdir"
	dst="$wdir/wcnmodem.bin"
	if ! skip "$dst"; then
		log "pulling $dev"
		adb exec-out cat "$dev" >"$TMP/wcnmodem.bin"
		want=$(adb shell blockdev --getsize64 "$dev" | tr -d '\r')
		got=$(stat -c %s "$TMP/wcnmodem.bin")
		[ "$want" = "$got" ] || die "wcnmodem: pulled $got bytes, partition is $want"
		mv "$TMP/wcnmodem.bin" "$dst"
	fi
	adb shell '[ -d /vendor/etc/wifi ] || mount /vendor 2>/dev/null || true'
	for f in /vendor/etc/wifi/wifi_board_config.ini \
		/vendor/etc/wifi_board_config.ini \
		/vendor/firmware/wifi_*.ini \
		/vendor/etc/wifi/wifi_*.ini \
		/vendor/etc/bt_configure_*.ini \
		/vendor/etc/bluetooth/bt_configure_*.ini; do
		for path in $(adb shell "ls -1 $f 2>/dev/null" | tr -d '\r'); do
			dst="$wdir/$(basename "$path")"
			skip "$dst" && continue
			log "pulling $path"
			adb exec-out cat "$path" >"$TMP/wireless.tmp"
			[ -s "$TMP/wireless.tmp" ] && mv "$TMP/wireless.tmp" "$dst"
		done
	done
	log "wireless firmware staged in $wdir"
}

pull_touchscreen() {
	need adb
	[ "$(adb shell id -u | tr -d '\r')" = 0 ] ||
		die "adb shell is not root; boot into OrangeFox/TWRP recovery first"
	local tdir="$OUT/touchscreen" dst f path found=0
	mkdir -p "$tdir"
	adb shell '[ -d /vendor/firmware ] || mount /vendor 2>/dev/null || true'
	for f in /vendor/firmware/nt36523b*.bin \
		/vendor/etc/firmware/nt36523b*.bin \
		/vendor/firmware_mnt/nt36523b*.bin \
		/vendor/firmware/tsp_novatek/nt36523b*.bin \
		/vendor/firmware/hx83102e*.bin \
		/vendor/etc/firmware/hx83102e*.bin \
		/vendor/firmware_mnt/hx83102e*.bin \
		/vendor/firmware/Himax*.bin \
		/vendor/firmware/focaltech_ts_fw_*.bin \
		/vendor/etc/firmware/focaltech_ts_fw_*.bin \
		/vendor/firmware_mnt/focaltech_ts_fw_*.bin; do
		for path in $(adb shell "ls -1 $f 2>/dev/null" | tr -d '\r'); do
			dst="$tdir/$(basename "$path")"
			found=1
			skip "$dst" && continue
			log "pulling $path"
			adb exec-out cat "$path" >"$TMP/ts.tmp"
			[ -s "$TMP/ts.tmp" ] && mv "$TMP/ts.tmp" "$dst"
		done
	done
	if [ "$found" = 0 ]; then
		warn "no nt36523b*.bin, hx83102e*.bin, or focaltech_ts_fw_*.bin found under /vendor on device"
	else
		log "touchscreen firmware staged in $tdir"
	fi
}

pull_audio() {
	need adb
	[ "$(adb shell id -u | tr -d '\r')" = 0 ] ||
		die "adb shell is not root; boot into OrangeFox/TWRP recovery first"
	local adir="$OUT/audio" dst f path found=0
	mkdir -p "$adir"
	adb shell '[ -d /vendor/firmware ] || mount /vendor 2>/dev/null || true'
	for f in /vendor/firmware/aw882xx_pid_*_acf.bin \
		/vendor/etc/firmware/aw882xx_pid_*_acf.bin; do
		for path in $(adb shell "ls -1 $f 2>/dev/null" | tr -d '\r'); do
			dst="$adir/$(basename "$path")"
			found=1
			skip "$dst" && continue
			log "pulling $path"
			adb exec-out cat "$path" >"$TMP/audio.tmp"
			[ -s "$TMP/audio.tmp" ] && mv "$TMP/audio.tmp" "$dst"
		done
	done
	if [ "$found" = 0 ]; then
		warn "no aw882xx_pid_*_acf.bin found under /vendor on device"
	else
		log "audio firmware staged in $adir"
	fi
}

[ "$PULL" = 1 ] && pull_adb
[ -n "$AP" ] && unpack_ap
if [ -z "$AP" ]; then
	[ "$PULL_WIRELESS" = 1 ] && pull_wireless
	[ "$PULL_TOUCHSCREEN" = 1 ] && pull_touchscreen
	[ "$PULL_AUDIO" = 1 ] && pull_audio
fi
mkdir -p "$OUT"

if [ -f "$BOOT" ]; then
	log "boot: header"
	header "$BOOT" "$OUT/boot_header.bin"
else
	warn "$BOOT missing; skipping boot_header.bin"
fi

base_tab=""
if [ -f "$RECOVERY" ]; then
	log "recovery: header and base DT table"
	header "$RECOVERY" "$OUT/recovery_header.bin"
	unpack_bootimg --boot_img "$RECOVERY" --out "$TMP/recovery" >/dev/null
	base_tab="$TMP/recovery/dtb"
fi
if [ -n "$base_tab" ] && [ -s "$base_tab" ]; then
	cp "$base_tab" "$OUT/stock_dtb.img"
	dump_table "$OUT/stock_dtb.img" "$OUT/extracted_dtb"
else
	# The stock boot dtb section is a small stub, not the base SoC DT.
	warn "no recovery dtb section; skipping stock_dtb.img and extracted_dtb/"
fi

if [ -f "$DTBO" ]; then
	log "dtbo: DT table"
	[ "$(magic "$DTBO")" = d7b7ab1e ] || die "$DTBO is not a DT table"
	head -c "$((16#$(xxd -s 4 -l 4 -p "$DTBO")))" "$DTBO" >"$OUT/stock_dtbo.img"
	dump_table "$OUT/stock_dtbo.img" "$OUT/extracted_dtbo"
else
	warn "$DTBO missing; skipping stock_dtbo.img and extracted_dtbo/"
fi

base=$(compgen -G "$OUT/extracted_dtb/dt_0_id_*.dts" || true)
overlay=$(compgen -G "$OUT/extracted_dtbo/dt_${DTBO_IDX}_id_*.dts" || true)
if [ -n "$base" ] && [ -n "$overlay" ]; then
	ov_id=${overlay##*_id_}
	ov_id=${ov_id%.dts}
	[ "$ov_id" = 0x1100 ] || warn "DTBO entry $DTBO_IDX has id $ov_id, not 0x1100"
	log "downstream DTS: base + dtbo entry $DTBO_IDX ($ov_id)"
	cp "$base" "$OUT/downstream_base.dts"
	cp "$overlay" "$OUT/downstream_overlay.dts"
	{
		echo "/* Base SoC DTS: Unisoc UMS512 (SharkL5Pro) */"
		cat "$base"
		echo
		echo
		echo "/* Board Overlay DTS: Samsung Galaxy Tab A8 SM-X200/X205 (id=$ov_id) */"
		cat "$overlay"
	} >"$OUT/downstream.dts"
else
	warn "base DT or dtbo entry $DTBO_IDX missing; skipping downstream*.dts"
fi

if [ -f "$LIVE" ]; then
	log "live FDT$([ "$SCRUB" = 1 ] && echo ' (masking device identifiers)')"
	cp "$LIVE" "$OUT/device_live.dtb"
	[ "$SCRUB" = 1 ] && scrub_fdt "$OUT/device_live.dtb"
	dtc -q -I dtb -O dts -o "$OUT/device_live.dts" "$OUT/device_live.dtb"
else
	warn "$LIVE missing; skipping device_live.*"
fi

log "dtbo-noop.img from $(basename "$NOOP_DTS")"
dtc -q -I dts -O dtb -o "$TMP/noop.dtb" "$NOOP_DTS"
mkdtboimg create "$TMP/noop.img" --page_size=2048 "$TMP/noop.dtb" --id=0x1100
avbtool add_hash_footer --image "$TMP/noop.img" --partition_name dtbo \
	--partition_size "$DTBO_PART_SIZE" --salt "$NOOP_SALT"
mv "$TMP/noop.img" "$OUT/dtbo-noop.img"

log "done: $OUT"
