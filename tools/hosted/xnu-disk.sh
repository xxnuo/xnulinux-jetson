#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Host-side disk image management and runtime hot-plug helper for XNU Linux.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
XNU_DISK_CTL=${XNU_DISK_CTL:-$SCRIPT_DIR/xnu-disk-ctl}
XNU_DISK_CTL_DEV=${XNU_DISK_CTL_DEV:-/dev/xnu-disk-ctl}
XNU_SYSFS_PARAMS=${XNU_SYSFS_PARAMS:-/sys/module/xnu/parameters}

usage() {
  cat <<'EOF'
Usage: xnu-disk.sh <subcommand> [options]

Subcommands:
  info <path>
      Report logical size, allocated bytes, sparse savings %, host free space,
      and active xnu.ko disk module parameters (if loaded).
  create <path> --size <SIZE> [--gpt] [--force]
      Create a 0-block sparse raw disk image (SIZE: bytes or K/M/G/T suffix).
      With --gpt, initialize Protective MBR + primary & backup 512B GPT headers.
  resize <img_path> <new_size> [--relocate-recovery] [--yes]
      Safely expand an offline sparse raw image, update Protective MBR + GPT
      headers (supports 512B/4096B sector GPT), and relocate a trailing
      Apple_APFS_Recovery partition so main APFS container can grow.
  attach <path> [--slot N] [--ro] [--label NAME] [--dev PATH]
      Validate and hot-attach a disk image or block device via xnu-disk-ctl.
  detach <slot> [--force] [--timeout-ms MS] [--dev PATH]
      Hot-detach a disk slot via xnu-disk-ctl.
  list [--json] [--dev PATH]
      List hot-plug disk slots via xnu-disk-ctl.
  guard [--path <path>] [--min-free-gb N] [--warn-pct N]
      Check host filesystem free space (defaults: min-free-gb=20, warn-pct=85).
EOF
}

die() {
  echo "xnu-disk.sh: $*" >&2
  exit 1
}

parse_size_bytes() {
  local raw=$1
  python3 - "$raw" <<'PY'
import re, sys
s = sys.argv[1].strip()
m = re.fullmatch(r'(\d+)\s*([KkMmGgTt](?:[Ii]?[Bb])?|[Bb])?', s)
if not m:
    sys.stderr.write(f"invalid size: {s}\n")
    sys.exit(1)
val = int(m.group(1))
unit = (m.group(2) or "B").upper()
mult = {
    "B": 1,
    "K": 1024, "KB": 1024, "KIB": 1024,
    "M": 1024**2, "MB": 1024**2, "MIB": 1024**2,
    "G": 1024**3, "GB": 1024**3, "GIB": 1024**3,
    "T": 1024**4, "TB": 1024**4, "TIB": 1024**4,
}[unit]
out = val * mult
if out <= 0:
    sys.stderr.write(f"size must be positive: {s}\n")
    sys.exit(1)
print(out)
PY
}

human_bytes() {
  awk -v b="$1" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " ")
    i = 1
    v = b + 0.0
    while (v >= 1024 && i < 5) { v /= 1024; i++ }
    if (i == 1) printf "%d B", b
    else printf "%.2f %s", v, u[i]
  }'
}

read_sysfs_param() {
  local name=$1 p
  p="$XNU_SYSFS_PARAMS/$name"
  if [ -r "$p" ]; then
    tr -d '\n' < "$p" 2>/dev/null || echo na
  else
    echo na
  fi
}

resolve_df_dir() {
  local p=$1
  if [ -d "$p" ]; then
    echo "$p"
    return
  fi
  while [ "$p" != "/" ] && [ "$p" != "." ]; do
    p=$(dirname "$p")
    if [ -d "$p" ]; then
      echo "$p"
      return
    fi
  done
  echo "/"
}

run_ctl() {
  local dev=$XNU_DISK_CTL_DEV
  local args=("$@")
  local i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    if [ "${args[$i]}" = "--dev" ] && [ $((i + 1)) -lt "${#args[@]}" ]; then
      dev=${args[$((i + 1))]}
      break
    fi
    i=$((i + 1))
  done
  [ -x "$XNU_DISK_CTL" ] || die "xnu-disk-ctl not found at $XNU_DISK_CTL (build with: make -C tools/hosted xnu-disk-ctl)"
  if [ -w "$dev" ]; then
    XNU_DISK_CTL_DEV="$dev" "$XNU_DISK_CTL" "${args[@]}"
  elif command -v sudo >/dev/null 2>&1; then
    sudo XNU_DISK_CTL_DEV="$dev" "$XNU_DISK_CTL" "${args[@]}"
  else
    XNU_DISK_CTL_DEV="$dev" "$XNU_DISK_CTL" "${args[@]}"
  fi
}

cmd_info() {
  local path=${1:-}
  [ -n "$path" ] || die "usage: xnu-disk.sh info <path>"
  [ -e "$path" ] || die "path not found: $path"

  local real_path logical_bytes alloc_bytes alloc_human savings_pct df_dir free_bytes free_gb
  real_path=$(readlink -f "$path")

  if [ -b "$real_path" ]; then
    logical_bytes=$(blockdev --getsize64 "$real_path" 2>/dev/null) || die "failed to read blockdev size: $real_path"
    alloc_bytes=na
    alloc_human=blockdev
    savings_pct=na
  elif [ -f "$real_path" ]; then
    logical_bytes=$(stat -c%s "$real_path")
    alloc_bytes=$(du -B1 "$real_path" | awk '{print $1}')
    alloc_human=$(du -h "$real_path" | awk '{print $1}')
    savings_pct=$(awk -v l="$logical_bytes" -v a="$alloc_bytes" 'BEGIN {
      if (l <= 0 || a >= l) { printf "0.0%%"; exit }
      printf "%.1f%%", ((l - a) * 100.0) / l
    }')
  else
    die "unsupported file type: $path"
  fi

  df_dir=$(resolve_df_dir "$real_path")
  free_bytes=$(df -P -B1 "$df_dir" 2>/dev/null | awk 'NR==2 {print $4}' || true)
  if [ -n "$free_bytes" ]; then
    free_gb=$(awk -v b="$free_bytes" 'BEGIN { printf "%.2f", b / 1073741824.0 }')
  else
    free_bytes=na
    free_gb=na
  fi

  echo "path: $path"
  echo "resolved_path: $real_path"
  echo "logical_bytes: $logical_bytes ($(human_bytes "$logical_bytes"))"
  echo "allocated_bytes: $alloc_bytes ($alloc_human)"
  echo "sparse_savings: $savings_pct"
  echo "host_free_bytes: $free_bytes (${free_gb} GiB on $df_dir)"

  if [ -d "$XNU_SYSFS_PARAMS" ]; then
    local p
    for p in disk disk_discard disk_discard_min_kb disk_discard_hits disk_discard_bytes disk_sg_hits; do
      echo "xnu.$p: $(read_sysfs_param "$p")"
    done
  fi
}

cmd_create() {
  local path="" size_spec="" gpt=0 force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size)
        [ $# -ge 2 ] || die "--size requires an argument"
        size_spec=$2
        shift 2
        ;;
      --gpt)
        gpt=1
        shift
        ;;
      --force)
        force=1
        shift
        ;;
      -h|--help)
        usage; exit 0
        ;;
      -*)
        die "unknown option for create: $1"
        ;;
      *)
        [ -z "$path" ] || die "unexpected positional argument: $1"
        path=$1
        shift
        ;;
    esac
  done

  [ -n "$path" ] || die "usage: xnu-disk.sh create <path> --size <SIZE> [--gpt] [--force]"
  [ -n "$size_spec" ] || die "create requires --size <SIZE>"

  if [ -e "$path" ] && [ "$force" != 1 ]; then
    die "target already exists (use --force to overwrite): $path"
  fi

  local bytes
  bytes=$(parse_size_bytes "$size_spec")
  if [ "$gpt" = 1 ] && [ "$bytes" -lt 34816 ]; then
    die "GPT image requires at least 34816 bytes (68 * 512)"
  fi

  mkdir -p "$(dirname "$path")"
  if [ -e "$path" ]; then
    truncate -s 0 "$path"
  fi
  truncate -s "$bytes" "$path"

  if [ "$gpt" = 1 ]; then
    python3 - "$path" "$bytes" <<'PY'
import os, struct, sys, uuid, zlib

path = sys.argv[1]
size_bytes = int(sys.argv[2])
sector = 512
total_lbas = size_bytes // sector
if total_lbas < 68:
    raise SystemExit("image too small for GPT")

num_entries = 128
entry_size = 128
entries_bytes = num_entries * entry_size
entries_lbas = (entries_bytes + sector - 1) // sector  # 32
first_usable = 2 + entries_lbas                        # 34
bak_entries_lba = total_lbas - 1 - entries_lbas
last_usable = bak_entries_lba - 1
alt_lba = total_lbas - 1

entries = bytearray(entries_bytes)
entries_crc = zlib.crc32(entries) & 0xFFFFFFFF

# Protective MBR (LBA 0)
mbr = bytearray(sector)
pmbr_lbas = min(0xFFFFFFFF, total_lbas - 1)
struct.pack_into("<B3sB3sII", mbr, 446, 0x00, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1, pmbr_lbas)
mbr[510:512] = b"\x55\xaa"

def build_gpt_header(my_lba, other_lba, part_lba, disk_guid_bytes):
    hdr = bytearray(sector)
    struct.pack_into(
        "<8sIIIIQQQQ16sQIII",
        hdr, 0,
        b"EFI PART",
        0x00010000,
        92,
        0,
        0,
        my_lba,
        other_lba,
        first_usable,
        last_usable,
        disk_guid_bytes,
        part_lba,
        num_entries,
        entry_size,
        entries_crc,
    )
    crc = zlib.crc32(hdr[:92]) & 0xFFFFFFFF
    struct.pack_into("<I", hdr, 16, crc)
    return bytes(hdr)

disk_guid = uuid.uuid4().bytes_le
prim_hdr = build_gpt_header(1, alt_lba, 2, disk_guid)
bak_hdr = build_gpt_header(alt_lba, 1, bak_entries_lba, disk_guid)

with open(path, "r+b") as f:
    f.seek(0)
    f.write(mbr)
    f.seek(sector)
    f.write(prim_hdr)
    f.seek(2 * sector)
    f.write(entries)
    f.seek(bak_entries_lba * sector)
    f.write(entries)
    f.seek(alt_lba * sector)
    f.write(bak_hdr)
    f.flush()
    os.fsync(f.fileno())
PY
  fi

  echo "created: $path ($bytes bytes, gpt=$gpt)"
}

check_disk_offline() {
  local real_img=$1 p val entry resolved
  if [ -r "$XNU_SYSFS_PARAMS/disk" ]; then
    val=$(tr -d '\n' < "$XNU_SYSFS_PARAMS/disk" 2>/dev/null || true)
    if [ -n "$val" ] && [ "$val" != "(null)" ]; then
      resolved=$(readlink -f "$val" 2>/dev/null || echo "$val")
      [ "$resolved" != "$real_img" ] || die "refusing to resize active primary disk: $real_img"
    fi
  fi

  if [ -r "$XNU_SYSFS_PARAMS/extra_disks" ]; then
    val=$(tr -d '\n' < "$XNU_SYSFS_PARAMS/extra_disks" 2>/dev/null || true)
    if [ -n "$val" ] && [ "$val" != "(null)" ]; then
      local IFS=','
      for entry in $val; do
        entry=${entry%%:*}
        [ -n "$entry" ] || continue
        resolved=$(readlink -f "$entry" 2>/dev/null || echo "$entry")
        [ "$resolved" != "$real_img" ] || die "refusing to resize active extra disk: $real_img"
      done
    fi
  fi

  if [ -x "$XNU_DISK_CTL" ] && [ -e "$XNU_DISK_CTL_DEV" ]; then
    local json_out=""
    if json_out=$(run_ctl list --json 2>/dev/null); then
      python3 - "$real_img" "$json_out" <<'PY'
import json, os, sys
target = sys.argv[1]
try:
    data = json.loads(sys.argv[2])
except Exception:
    sys.exit(0)
slots = data if isinstance(data, list) else data.get("slots", [])
for s in slots:
    p = s.get("path") or ""
    if not p:
        continue
    try:
        rp = os.path.realpath(p)
    except Exception:
        rp = p
    if rp == target:
        sys.stderr.write(f"refusing to resize attached hot-plug disk (slot {s.get('slot')}): {target}\n")
        sys.exit(1)
PY
    fi
  fi
}

cmd_resize() {
  local img_path="" new_size="" yes_flag=0 relocate_recovery=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y)
        yes_flag=1
        shift
        ;;
      --relocate-recovery)
        relocate_recovery=1
        shift
        ;;
      -h|--help)
        usage; exit 0
        ;;
      -*)
        die "unknown option for resize: $1"
        ;;
      *)
        if [ -z "$img_path" ]; then
          img_path=$1
        elif [ -z "$new_size" ]; then
          new_size=$1
        else
          die "unexpected positional argument: $1"
        fi
        shift
        ;;
    esac
  done
  : "$yes_flag"

  [ -n "$img_path" ] && [ -n "$new_size" ] || die "usage: xnu-disk.sh resize <img_path> <new_size> [--relocate-recovery]"
  [ -e "$img_path" ] || die "image not found: $img_path"
  local real_img
  real_img=$(readlink -f "$img_path")
  if [ -b "$real_img" ] || [ ! -f "$real_img" ]; then
    die "resize only supports regular image files: $img_path"
  fi

  check_disk_offline "$real_img"

  local cur_bytes new_bytes
  cur_bytes=$(stat -c%s "$real_img")
  new_bytes=$(parse_size_bytes "$new_size")
  if [ "$new_bytes" -lt "$cur_bytes" ]; then
    die "new size ($new_bytes bytes) must not be smaller than current size ($cur_bytes bytes)"
  fi
  if [ "$new_bytes" -eq "$cur_bytes" ] && [ "$relocate_recovery" != 1 ]; then
    die "new size ($new_bytes bytes) must be greater than current size ($cur_bytes bytes)"
  fi

  truncate -s "$new_bytes" "$real_img"
  if ! python3 - "$real_img" "$cur_bytes" "$new_bytes" <<'PY'
import ctypes, errno, os, struct, sys, uuid, zlib

path = sys.argv[1]
cur_bytes = int(sys.argv[2])
new_bytes = int(sys.argv[3])

APPLE_APFS_GUID = uuid.UUID("7C3457EF-0000-11AA-AA11-00306543ECAC").bytes_le
APPLE_APFS_RECOVERY_GUID = uuid.UUID("52637672-7900-11AA-AA11-00306543ECAC").bytes_le
ZERO_GUID = b"\x00" * 16

def punch_hole(fd, off, length):
    if length <= 0:
        return
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        fn = libc.fallocate
        fn.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int64, ctypes.c_int64]
        fn.restype = ctypes.c_int
        if fn(fd, 0x03, off, length) == 0:
            return
    except Exception:
        pass
    pos = off
    rem = length
    z = b"\x00" * 65536
    while rem > 0:
        n = min(rem, len(z))
        os.pwrite(fd, z[:n], pos)
        pos += n
        rem -= n

def copy_sparse_range(fd, src_off, dst_off, total_bytes):
    chunk_sz = 4 * 1024 * 1024
    copied = 0
    if dst_off >= src_off + total_bytes or src_off >= dst_off + total_bytes:
        # Non-overlapping: walk allocated extents with SEEK_DATA / SEEK_HOLE when supported
        pos = src_off
        end = src_off + total_bytes
        while pos < end:
            try:
                data_off = os.lseek(fd, pos, os.SEEK_DATA)
            except OSError as e:
                if e.errno == errno.ENXIO:
                    break
                data_off = pos
            if data_off >= end:
                break
            try:
                hole_off = os.lseek(fd, data_off, os.SEEK_HOLE)
            except OSError:
                hole_off = end
            ext_end = min(hole_off, end)
            p = data_off
            while p < ext_end:
                n = min(chunk_sz, ext_end - p)
                buf = os.pread(fd, n, p)
                if buf and any(buf):
                    os.pwrite(fd, buf, dst_off + (p - src_off))
                    copied += len(buf)
                p += n
            pos = ext_end
    else:
        # Overlapping forward move (dst_off > src_off): copy reverse chunks
        rem = total_bytes
        while rem > 0:
            n = min(chunk_sz, rem)
            off = rem - n
            buf = os.pread(fd, n, src_off + off)
            if buf and any(buf):
                os.pwrite(fd, buf, dst_off + off)
                copied += len(buf)
            elif dst_off + off < src_off + total_bytes:
                punch_hole(fd, dst_off + off, n)
            rem -= n
    return copied

def pread_at(fd, size, offset):
    chunks = []
    rem = size
    pos = offset
    while rem > 0:
        b = os.pread(fd, rem, pos)
        if not b:
            break
        chunks.append(b)
        pos += len(b)
        rem -= len(b)
    return b"".join(chunks)

def pwrite_at(fd, data, offset):
    view = memoryview(data)
    written = 0
    while written < len(view):
        n = os.pwrite(fd, view[written:], offset + written)
        if n <= 0:
            raise OSError("short pwrite")
        written += n

with open(path, "r+b", buffering=0) as f:
    fd = f.fileno()
    # Detect sector size (512 or 4096) from Primary GPT signature at LBA 1
    sector = None
    for cand in (512, 4096):
        if pread_at(fd, 8, cand) == b"EFI PART":
            sector = cand
            break
    if sector is None:
        raise SystemExit("Primary GPT header ('EFI PART') not found at offset 512 or 4096")

    if new_bytes % sector != 0:
        raise SystemExit(f"new size {new_bytes} is not aligned to {sector}-byte sectors")

    hdr_raw = bytearray(pread_at(fd, sector, sector))
    if len(hdr_raw) != sector:
        raise SystemExit("failed to read full primary GPT header")

    (
        sig, revision, hdr_size, hdr_crc, reserved,
        my_lba, alt_lba, first_usable, last_usable, disk_guid,
        part_entry_lba, num_entries, entry_size, part_array_crc,
    ) = struct.unpack("<8sIIIIQQQQ16sQIII", hdr_raw[:92])

    if sig != b"EFI PART":
        raise SystemExit("invalid GPT signature")
    if (revision >> 16) < 1:
        raise SystemExit(f"unsupported GPT revision: 0x{revision:08x}")
    if hdr_size < 92 or hdr_size > sector:
        raise SystemExit(f"invalid GPT HeaderSize: {hdr_size}")
    if my_lba != 1:
        raise SystemExit(f"unexpected primary MyLBA: {my_lba}")
    if num_entries == 0 or entry_size < 128 or (entry_size % 8) != 0:
        raise SystemExit(f"invalid GPT entry geometry: num={num_entries} size={entry_size}")
    if part_entry_lba < 2:
        raise SystemExit(f"invalid PartitionEntryLBA: {part_entry_lba}")

    hdr_check = bytearray(hdr_raw[:hdr_size])
    hdr_check[16:20] = b"\x00\x00\x00\x00"
    if (zlib.crc32(hdr_check) & 0xFFFFFFFF) != hdr_crc:
        raise SystemExit("primary GPT HeaderCRC32 mismatch")

    entries_bytes = num_entries * entry_size
    entries = bytearray(pread_at(fd, entries_bytes, part_entry_lba * sector))
    if len(entries) != entries_bytes:
        raise SystemExit("failed to read primary GPT partition entry array")
    if (zlib.crc32(entries) & 0xFFFFFFFF) != part_array_crc:
        raise SystemExit("primary GPT PartitionEntryArrayCRC32 mismatch")

    total_lbas = new_bytes // sector
    entries_lbas = (entries_bytes + sector - 1) // sector
    new_alt_lba = total_lbas - 1
    new_backup_entries_lba = total_lbas - 1 - entries_lbas
    new_last_usable_lba = new_backup_entries_lba - 1

    if new_last_usable_lba < last_usable or new_last_usable_lba < first_usable:
        raise SystemExit(
            f"new LastUsableLBA ({new_last_usable_lba}) invalid relative to old ({last_usable})"
        )

    # Zero stale backup GPT region at the old end of disk before writing new backup
    old_backup_entries_lba = alt_lba - entries_lbas
    if new_alt_lba != alt_lba and alt_lba > last_usable and old_backup_entries_lba >= first_usable:
        stale_start = old_backup_entries_lba * sector
        stale_end = min(cur_bytes, (alt_lba + 1) * sector)
        if stale_end > stale_start:
            punch_hole(fd, stale_start, stale_end - stale_start)

    # Relocate trailing Apple_APFS_Recovery to the new end of disk when it blocks Apple_APFS growth
    active_parts = []
    for idx in range(num_entries):
        off = idx * entry_size
        ptype = bytes(entries[off:off + 16])
        if ptype == ZERO_GUID:
            continue
        pstart, pend = struct.unpack_from("<QQ", entries, off + 32)
        active_parts.append((idx, ptype, pstart, pend))

    if active_parts:
        tail_idx, tail_type, tail_start, tail_end = max(active_parts, key=lambda x: x[3])
        prev_parts = [p for p in active_parts if p[0] != tail_idx]
        prev_end = max((p[3] for p in prev_parts), default=first_usable - 1)
        has_apfs_before = any(p[1] == APPLE_APFS_GUID and p[3] < tail_start for p in prev_parts)
        if (
            tail_type == APPLE_APFS_RECOVERY_GUID
            and has_apfs_before
            and prev_end < tail_start
            and tail_end < new_last_usable_lba
        ):
            part_lbas = tail_end - tail_start + 1
            align = max(1, 4096 // sector)
            new_start = ((new_last_usable_lba - part_lbas + 1) // align) * align
            new_end = new_start + part_lbas - 1
            if new_start > tail_start and new_start > prev_end:
                copied = copy_sparse_range(fd, tail_start * sector, new_start * sector, part_lbas * sector)
                vacated_end = min((tail_end + 1) * sector, new_start * sector)
                if vacated_end > tail_start * sector:
                    punch_hole(fd, tail_start * sector, vacated_end - tail_start * sector)
                struct.pack_into("<QQ", entries, tail_idx * entry_size + 32, new_start, new_end)
                part_array_crc = zlib.crc32(entries) & 0xFFFFFFFF
                print(
                    f"recovery_relocated: partition={tail_idx + 1} "
                    f"old_lba={tail_start}..{tail_end} new_lba={new_start}..{new_end} copied_bytes={copied}"
                )

    # Write updated Primary partition entry array
    pwrite_at(fd, entries, part_entry_lba * sector)

    # Update Primary GPT header
    prim = bytearray(hdr_raw)
    struct.pack_into("<Q", prim, 32, new_alt_lba)
    struct.pack_into("<Q", prim, 48, new_last_usable_lba)
    struct.pack_into("<I", prim, 88, part_array_crc)
    prim[16:20] = b"\x00\x00\x00\x00"
    prim_crc = zlib.crc32(prim[:hdr_size]) & 0xFFFFFFFF
    struct.pack_into("<I", prim, 16, prim_crc)
    pwrite_at(fd, prim, 1 * sector)

    # Write Backup partition entry array
    pwrite_at(fd, entries, new_backup_entries_lba * sector)

    # Construct and write Backup GPT header
    bak = bytearray(prim)
    struct.pack_into("<Q", bak, 24, new_alt_lba)
    struct.pack_into("<Q", bak, 32, 1)
    struct.pack_into("<Q", bak, 48, new_last_usable_lba)
    struct.pack_into("<Q", bak, 72, new_backup_entries_lba)
    bak[16:20] = b"\x00\x00\x00\x00"
    bak_crc = zlib.crc32(bak[:hdr_size]) & 0xFFFFFFFF
    struct.pack_into("<I", bak, 16, bak_crc)
    pwrite_at(fd, bak, new_alt_lba * sector)

    # Update Protective MBR partition 1 SizeInLBA if present
    mbr = bytearray(pread_at(fd, 512, 0))
    if len(mbr) == 512 and mbr[510:512] == b"\x55\xaa" and mbr[446 + 4] == 0xEE:
        pmbr_size = min(0xFFFFFFFF, total_lbas - 1)
        struct.pack_into("<I", mbr, 446 + 12, pmbr_size)
        pwrite_at(fd, mbr, 0)

    os.fsync(fd)

print(
    f"gpt_resized: path={path} sector_size={sector} old_bytes={cur_bytes} new_bytes={new_bytes} "
    f"alternate_lba={new_alt_lba} last_usable_lba={new_last_usable_lba} "
    f"backup_entries_lba={new_backup_entries_lba} entries_crc32=0x{part_array_crc:08x}"
)
PY
  then
    truncate -s "$cur_bytes" "$real_img" 2>/dev/null || true
    exit 1
  fi

  echo "guest_reminder: diskutil repairDisk disk0 && diskutil apfs resizeContainer disk0s2 0"
}

cmd_attach() {
  local path=${1:-}
  [ -n "$path" ] || die "usage: xnu-disk.sh attach <path> [--slot N] [--ro] [--label NAME] [--dev PATH]"
  shift
  [ -f "$path" ] || [ -b "$path" ] || die "attach target must be an existing regular file or block device: $path"
  local real_path
  real_path=$(readlink -f "$path")
  run_ctl attach "$real_path" "$@"
}

cmd_detach() {
  [ $# -ge 1 ] || die "usage: xnu-disk.sh detach <slot> [--force] [--timeout-ms MS] [--dev PATH]"
  run_ctl detach "$@"
}

cmd_list() {
  run_ctl list "$@"
}

cmd_guard() {
  local path="" min_free_gb=20 warn_pct=85
  while [ $# -gt 0 ]; do
    case "$1" in
      --path)
        [ $# -ge 2 ] || die "--path requires an argument"
        path=$2; shift 2 ;;
      --min-free-gb)
        [ $# -ge 2 ] || die "--min-free-gb requires an argument"
        min_free_gb=$2; shift 2 ;;
      --warn-pct)
        [ $# -ge 2 ] || die "--warn-pct requires an argument"
        warn_pct=$2; shift 2 ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        die "unknown option for guard: $1" ;;
    esac
  done

  if [ -z "$path" ] && [ -r "$XNU_SYSFS_PARAMS/disk" ]; then
    path=$(tr -d '\n' < "$XNU_SYSFS_PARAMS/disk" 2>/dev/null || true)
    [ "$path" = "(null)" ] && path=""
  fi
  [ -n "$path" ] || path="."

  local df_line df_dir avail_bytes used_pct_raw used_pct free_gb status=ok
  if [ -n "${GUARD_DF_OVERRIDE:-}" ]; then
    df_line=$(printf '%s\n' "$GUARD_DF_OVERRIDE" | tail -n 1)
  else
    df_dir=$(resolve_df_dir "$path")
    df_line=$(df -P -B1 "$df_dir" 2>/dev/null | tail -n 1) || die "df failed for $df_dir"
  fi

  read -r _ _ _ avail_bytes used_pct_raw _ <<< "$df_line"
  used_pct=${used_pct_raw%\%}
  case "$avail_bytes" in ''|*[!0-9]*) die "unable to parse df available bytes: $df_line" ;; esac
  case "$used_pct" in ''|*[!0-9]*) die "unable to parse df used percentage: $df_line" ;; esac

  free_gb=$((avail_bytes / 1073741824))
  if [ "$avail_bytes" -lt $((min_free_gb * 1073741824)) ] || [ "$used_pct" -ge "$warn_pct" ]; then
    status=warn
  fi

  echo "disk_free_gb=$free_gb disk_used_pct=$used_pct status=$status"
  [ "$status" = ok ]
}

sub=${1:-}
[ -n "$sub" ] || { usage >&2; exit 2; }
shift

case "$sub" in
  info) cmd_info "$@" ;;
  create) cmd_create "$@" ;;
  resize) cmd_resize "$@" ;;
  attach) cmd_attach "$@" ;;
  detach) cmd_detach "$@" ;;
  list) cmd_list "$@" ;;
  guard) cmd_guard "$@" ;;
  -h|--help|help) usage ;;
  *) echo "unknown subcommand: $sub" >&2; usage >&2; exit 2 ;;
esac
