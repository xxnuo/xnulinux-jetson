#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for tools/hosted/xnu-disk.sh: sparse create/info/guard, GPT 512B/4096B resize, active-disk guards, and ctl wrapper.
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: xnu-disk.test.sh requires Linux"; exit 0; }
sandbox_repo tools/hosted/xnu-disk.sh

DISK_SH="$T/repo/tools/hosted/xnu-disk.sh"
chmod +x "$DISK_SH"

# ---- 1. create sparse image (raw & --gpt, --force)
RAW="$T/sparse.img"
"$DISK_SH" create "$RAW" --size 64M > "$T/create-raw.out" 2>&1; s=$?
check 'create raw sparse image exits 0 and allocates 0 blocks' \
  [ "$s" = 0 -a "$(stat -c%s "$RAW")" = 67108864 -a "$(stat -c%b "$RAW")" = 0 ]

"$DISK_SH" create "$RAW" --size 64M > "$T/create-dup.out" 2>&1; s=$?
check 'create refuses to overwrite existing image without --force' [ "$s" != 0 ]

"$DISK_SH" create "$RAW" --size 128M --force > "$T/create-force.out" 2>&1; s=$?
check 'create --force overwrites and resizes sparse image cleanly' \
  [ "$s" = 0 -a "$(stat -c%s "$RAW")" = 134217728 -a "$(stat -c%b "$RAW")" = 0 ]

GPT512="$T/gpt512.img"
"$DISK_SH" create "$GPT512" --size 64M --gpt > "$T/create-gpt.out" 2>&1; s=$?
check 'create --gpt initializes 64M image with valid 512B Protective MBR + Primary/Backup GPT' \
  eval '[ "$s" = 0 ] && python3 - "$GPT512" 67108864 512 <<'\''PY'\''
import struct, sys, zlib
path, exp_bytes, sec = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
total_lbas = exp_bytes // sec
with open(path, "rb") as f:
    mbr = f.read(512)
    assert mbr[510:512] == b"\x55\xaa" and mbr[446 + 4] == 0xEE
    assert struct.unpack_from("<I", mbr, 446 + 12)[0] == min(0xFFFFFFFF, total_lbas - 1)
    f.seek(sec)
    p = bytearray(f.read(sec))
    sig, rev, hsz, pcrc, _, my, alt, first_u, last_u, guid, pe_lba, nent, esz, ecrc = struct.unpack("<8sIIIIQQQQ16sQIII", p[:92])
    assert sig == b"EFI PART" and my == 1 and alt == total_lbas - 1
    p_chk = bytearray(p[:hsz]); p_chk[16:20] = b"\x00" * 4
    assert (zlib.crc32(p_chk) & 0xFFFFFFFF) == pcrc
    f.seek(pe_lba * sec)
    entries = f.read(nent * esz)
    assert (zlib.crc32(entries) & 0xFFFFFFFF) == ecrc
    f.seek(alt * sec)
    b = bytearray(f.read(sec))
    bsig, brev, bhsz, bcrc, _, bmy, balt, bfirst_u, blast_u, bguid, bpe_lba, bnent, besz, becrc = struct.unpack("<8sIIIIQQQQ16sQIII", b[:92])
    assert bsig == b"EFI PART" and bmy == alt and balt == 1 and blast_u == last_u
    b_chk = bytearray(b[:bhsz]); b_chk[16:20] = b"\x00" * 4
    assert (zlib.crc32(b_chk) & 0xFFFFFFFF) == bcrc
    f.seek(bpe_lba * sec)
    bentries = f.read(bnent * besz)
    assert (zlib.crc32(bentries) & 0xFFFFFFFF) == becrc
PY'

# ---- 2. resize 512B and 4096B GPT images with sample partitions + independent verification
python3 - "$T" <<'PY'
import os, struct, sys, uuid, zlib

def make_gpt_with_parts(path, size_bytes, sector):
    total_lbas = size_bytes // sector
    num_entries = 128
    entry_size = 128
    entries_bytes = num_entries * entry_size
    entries_lbas = (entries_bytes + sector - 1) // sector
    first_usable = 2 + entries_lbas
    bak_entries_lba = total_lbas - 1 - entries_lbas
    last_usable = bak_entries_lba - 1
    alt_lba = total_lbas - 1

    entries = bytearray(entries_bytes)
    # Partition 1: EFI System Partition
    efi_type = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B").bytes_le
    apfs_type = uuid.UUID("7C3457EF-0000-11AA-AA11-00306543ECAC").bytes_le
    struct.pack_into("<16s16sQQQ72s", entries, 0,
                     efi_type, uuid.uuid4().bytes_le, first_usable, first_usable + 99, 0,
                     "EFI".encode("utf-16-le"))
    struct.pack_into("<16s16sQQQ72s", entries, entry_size,
                     apfs_type, uuid.uuid4().bytes_le, first_usable + 100, last_usable, 0,
                     "Container".encode("utf-16-le"))
    entries_crc = zlib.crc32(entries) & 0xFFFFFFFF

    mbr = bytearray(512)
    struct.pack_into("<B3sB3sII", mbr, 446, 0x00, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1, min(0xFFFFFFFF, total_lbas - 1))
    mbr[510:512] = b"\x55\xaa"

    disk_guid = uuid.uuid4().bytes_le
    def mk_hdr(my_lba, other_lba, pe_lba):
        h = bytearray(sector)
        struct.pack_into("<8sIIIIQQQQ16sQIII", h, 0,
                         b"EFI PART", 0x00010000, 92, 0, 0,
                         my_lba, other_lba, first_usable, last_usable,
                         disk_guid, pe_lba, num_entries, entry_size, entries_crc)
        struct.pack_into("<I", h, 16, zlib.crc32(h[:92]) & 0xFFFFFFFF)
        return bytes(h)

    with open(path, "wb") as f:
        f.truncate(size_bytes)
        f.seek(0); f.write(mbr)
        f.seek(sector); f.write(mk_hdr(1, alt_lba, 2))
        f.seek(2 * sector); f.write(entries)
        f.seek(bak_entries_lba * sector); f.write(entries)
        f.seek(alt_lba * sector); f.write(mk_hdr(alt_lba, 1, bak_entries_lba))

tdir = sys.argv[1]
make_gpt_with_parts(os.path.join(tdir, "part512.img"), 32 * 1024 * 1024, 512)
make_gpt_with_parts(os.path.join(tdir, "part4096.img"), 32 * 1024 * 1024, 4096)
PY

verify_gpt_resized() {
  local img=$1 new_bytes=$2 sector=$3 old_alt_offset=$4
  python3 - "$img" "$new_bytes" "$sector" "$old_alt_offset" <<'PY'
import os, struct, sys, zlib
path, new_bytes, sec, old_alt_off = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
assert os.path.getsize(path) == new_bytes
total_lbas = new_bytes // sec
with open(path, "rb") as f:
    mbr = f.read(512)
    assert mbr[510:512] == b"\x55\xaa" and mbr[446 + 4] == 0xEE
    assert struct.unpack_from("<I", mbr, 446 + 12)[0] == min(0xFFFFFFFF, total_lbas - 1)

    f.seek(sec)
    p = bytearray(f.read(sec))
    sig, rev, hsz, pcrc, _, my, alt, first_u, last_u, guid, pe_lba, nent, esz, ecrc = struct.unpack("<8sIIIIQQQQ16sQIII", p[:92])
    entries_lbas = (nent * esz + sec - 1) // sec
    exp_alt = total_lbas - 1
    exp_bak_pe = total_lbas - 1 - entries_lbas
    exp_last_u = exp_bak_pe - 1
    assert sig == b"EFI PART" and my == 1
    assert alt == exp_alt, f"alt {alt} != {exp_alt}"
    assert last_u == exp_last_u, f"last_u {last_u} != {exp_last_u}"
    p_chk = bytearray(p[:hsz]); p_chk[16:20] = b"\x00" * 4
    assert (zlib.crc32(p_chk) & 0xFFFFFFFF) == pcrc

    f.seek(pe_lba * sec)
    entries = f.read(nent * esz)
    assert (zlib.crc32(entries) & 0xFFFFFFFF) == ecrc
    # Confirm sample partition 1 name survived
    assert "EFI".encode("utf-16-le") in entries[:esz]

    # Confirm stale backup header at old end of file was cleared
    f.seek(old_alt_off)
    assert f.read(8) == b"\x00" * 8, "stale backup GPT signature still present!"

    f.seek(exp_alt * sec)
    b = bytearray(f.read(sec))
    bsig, brev, bhsz, bcrc, _, bmy, balt, bfirst_u, blast_u, bguid, bpe_lba, bnent, besz, becrc = struct.unpack("<8sIIIIQQQQ16sQIII", b[:92])
    assert bsig == b"EFI PART" and bmy == exp_alt and balt == 1
    assert blast_u == exp_last_u and bpe_lba == exp_bak_pe and becrc == ecrc
    b_chk = bytearray(b[:bhsz]); b_chk[16:20] = b"\x00" * 4
    assert (zlib.crc32(b_chk) & 0xFFFFFFFF) == bcrc

    f.seek(bpe_lba * sec)
    bentries = f.read(bnent * besz)
    assert bentries == entries and (zlib.crc32(bentries) & 0xFFFFFFFF) == ecrc
PY
}

PART512="$T/part512.img"
OLD512_ALT=$((32 * 1024 * 1024 - 512))
"$DISK_SH" resize "$PART512" 96M > "$T/resize512.out" 2>&1; s=$?
check 'resize 512B-sector GPT image from 32M to 96M succeeds with valid CRC32 & guest reminder' \
  eval '[ "$s" = 0 ] && grep -q "diskutil apfs resizeContainer disk0s2 0" "$T/resize512.out" && verify_gpt_resized "$PART512" 100663296 512 "$OLD512_ALT"'

PART4096="$T/part4096.img"
OLD4096_ALT=$((32 * 1024 * 1024 - 4096))
"$DISK_SH" resize "$PART4096" 96M > "$T/resize4096.out" 2>&1; s=$?
check 'resize 4096B-sector GPT image from 32M to 96M succeeds with valid CRC32 & backup array' \
  eval '[ "$s" = 0 ] && verify_gpt_resized "$PART4096" 100663296 4096 "$OLD4096_ALT"'

# Synthetic 3-partition Apple Silicon GPT layout (ISC + APFS + trailing Apple_APFS_Recovery)
APFS_REC="$T/apfs-rec.img"
truncate -s $((64 * 1024 * 1024)) "$APFS_REC"
python3 - "$APFS_REC" <<'PY'
import struct, sys, uuid, zlib
path = sys.argv[1]
sector = 512
sz = 64 * 1024 * 1024
total_lbas = sz // sector
bak_entries_lba = total_lbas - 33
last_usable = bak_entries_lba - 1
alt_lba = total_lbas - 1
entries = bytearray(128 * 128)
isc_guid = uuid.UUID("69646961-6700-11AA-AA11-00306543ECAC").bytes_le
apfs_guid = uuid.UUID("7C3457EF-0000-11AA-AA11-00306543ECAC").bytes_le
rec_guid = uuid.UUID("52637672-7900-11AA-AA11-00306543ECAC").bytes_le
parts = [
    (isc_guid, 40, 2047, "EFI_iSC"),
    (apfs_guid, 2048, 100000, "MacintoshHD"),
    (rec_guid, 100008, last_usable, "RecoveryOS"),
]
for idx, (tg, s_lba, e_lba, name) in enumerate(parts):
    off = idx * 128
    entries[off:off+16] = tg
    entries[off+16:off+32] = uuid.uuid4().bytes_le
    struct.pack_into("<QQ", entries, off+32, s_lba, e_lba)
    entries[off+56:off+56+len(name.encode("utf-16-le"))] = name.encode("utf-16-le")
ecrc = zlib.crc32(entries) & 0xFFFFFFFF
mbr = bytearray(sector)
struct.pack_into("<B3sB3sII", mbr, 446, 0x00, b"\x00\x02\x00", 0xEE, b"\xff\xff\xff", 1, total_lbas - 1)
mbr[510:512] = b"\x55\xaa"
def hdr(my_lba, o_lba, plba):
    h = bytearray(sector)
    struct.pack_into("<8sIIIIQQQQ16sQIII", h, 0, b"EFI PART", 0x00010000, 92, 0, 0, my_lba, o_lba, 34, last_usable, uuid.UUID("11111111-2222-3333-4444-555555555555").bytes_le, plba, 128, 128, ecrc)
    struct.pack_into("<I", h, 16, zlib.crc32(h[:92]) & 0xFFFFFFFF)
    return h
with open(path, "r+b") as f:
    f.seek(0); f.write(mbr)
    f.seek(512); f.write(hdr(1, alt_lba, 2))
    f.seek(1024); f.write(entries)
    f.seek(bak_entries_lba * 512); f.write(entries)
    f.seek(alt_lba * 512); f.write(hdr(alt_lba, 1, bak_entries_lba))
    f.seek(100008 * 512); f.write(b"REC_HEAD_DATA_1234" * 16)
    f.seek(last_usable * 512); f.write(b"REC_TAIL_DATA_5678" * 16)
PY
OLD_REC_ALT=$((64 * 1024 * 1024 - 512))
"$DISK_SH" resize "$APFS_REC" 128M > "$T/resize-rec.out" 2>&1; s=$?
check 'resize relocates trailing Apple_APFS_Recovery and preserves payload + CRC32' \
  eval '[ "$s" = 0 ] && grep -q "recovery_relocated:" "$T/resize-rec.out" && verify_gpt_resized "$APFS_REC" $((128 * 1024 * 1024)) 512 "$OLD_REC_ALT" && python3 - "$APFS_REC" <<'\''PY'\''
import struct, sys
with open(sys.argv[1], "rb") as f:
    f.seek(1024 + 2 * 128 + 32)
    ns, ne = struct.unpack("<QQ", f.read(16))
    assert ns > 200000 and ns % 8 == 0 and ne <= (128 * 1024 * 1024 // 512) - 34, (ns, ne)
    f.seek(ns * 512); assert f.read(len(b"REC_HEAD_DATA_1234" * 16)) == b"REC_HEAD_DATA_1234" * 16
    f.seek(ne * 512); assert f.read(len(b"REC_TAIL_DATA_5678" * 16)) == b"REC_TAIL_DATA_5678" * 16
    f.seek(100008 * 512); assert f.read(512) == b"\x00" * 512
PY'

"$DISK_SH" resize "$PART512" 64M > "$T/resize-shrink.out" 2>&1; s=$?
check 'resize rejects shrinking an image' [ "$s" != 0 ]

mkdir -p "$T/sysfs"
echo "$PART512" > "$T/sysfs/disk"
echo 1 > "$T/sysfs/disk_discard"
echo 64 > "$T/sysfs/disk_discard_min_kb"
echo 12 > "$T/sysfs/disk_discard_hits"
echo 4096 > "$T/sysfs/disk_discard_bytes"
echo 99 > "$T/sysfs/disk_sg_hits"
ln -s "$PART512" "$T/part512.link"
XNU_SYSFS_PARAMS="$T/sysfs" "$DISK_SH" resize "$T/part512.link" 128M > "$T/resize-active.out" 2>&1; s=$?
check 'resize refuses active disk matching mocked /sys/module/xnu/parameters/disk (including symlinks)' \
  eval '[ "$s" != 0 ] && grep -q "refusing to resize active primary disk" "$T/resize-active.out"'

# ---- 3. info
XNU_SYSFS_PARAMS="$T/sysfs" "$DISK_SH" info "$RAW" > "$T/info.out" 2>&1; s=$?
check 'info reports logical size, allocated bytes, sparse savings, and xnu.ko sysfs params' \
  eval '[ "$s" = 0 ] && grep -q "logical_bytes: 134217728" "$T/info.out" && grep -q "allocated_bytes: 0" "$T/info.out" && grep -q "sparse_savings: 100.0%" "$T/info.out" && grep -q "xnu.disk_discard_min_kb: 64" "$T/info.out"'

# ---- 4. guard
GUARD_DF_OVERRIDE="Filesystem 1B-blocks Used Available Capacity Mounted
/dev/test 200000000000 50000000000 150000000000 25% /" \
  "$DISK_SH" guard --path "$T" --min-free-gb 20 --warn-pct 85 > "$T/guard-ok.out" 2>&1; s=$?
check 'guard exits 0 and prints status=ok when free space exceeds thresholds' \
  eval '[ "$s" = 0 ] && grep -q "status=ok" "$T/guard-ok.out"'

"$DISK_SH" guard --path "$T" --min-free-gb 9999999 > "$T/guard-lowgb.out" 2>&1; s=$?
check 'guard exits 1 and prints status=warn when --min-free-gb is impossible' \
  eval '[ "$s" = 1 ] && grep -q "status=warn" "$T/guard-lowgb.out"'

GUARD_DF_OVERRIDE="/dev/test 200000000000 10000000000 190000000000 5% /" \
  "$DISK_SH" guard --path "$T" --min-free-gb 1 --warn-pct 1 > "$T/guard-pct.out" 2>&1; s=$?
check 'guard exits 1 and prints status=warn when --warn-pct threshold is met' \
  eval '[ "$s" = 1 ] && grep -q "status=warn" "$T/guard-pct.out"'

# ---- 5. attach / detach / list wrapper
export T
cat > "$T/fake-ctl" <<'EOF'
#!/bin/bash
echo "ctl $*" >> "$T/calls"
if [ "${1:-}" = list ] && [ "${2:-}" = --json ]; then
  echo '[]'
fi
EOF
chmod +x "$T/fake-ctl"
: > "$T/fake-ctl-dev"

XNU_DISK_CTL="$T/fake-ctl" XNU_DISK_CTL_DEV="$T/fake-ctl-dev" \
  "$DISK_SH" attach "$T/part512.link" --slot 2 --ro --label extra > "$T/attach.out" 2>&1; s=$?
check 'attach resolves symlink to realpath and forwards flags to xnu-disk-ctl' \
  eval '[ "$s" = 0 ] && called "^ctl attach $PART512 --slot 2 --ro --label extra$"'

XNU_DISK_CTL="$T/fake-ctl" XNU_DISK_CTL_DEV="$T/fake-ctl-dev" \
  "$DISK_SH" attach "$T/nonexistent.img" > "$T/attach-bad.out" 2>&1; s=$?
check 'attach rejects nonexistent target path' [ "$s" != 0 ]

XNU_DISK_CTL="$T/fake-ctl" XNU_DISK_CTL_DEV="$T/fake-ctl-dev" \
  "$DISK_SH" detach 2 --force --timeout-ms 1500 > "$T/detach.out" 2>&1; s=$?
check 'detach forwards slot and flags to xnu-disk-ctl' \
  eval '[ "$s" = 0 ] && called "^ctl detach 2 --force --timeout-ms 1500$"'

# ---- 6. xnu-tune-host.sh --status disk_free_gb and disk_warn
sed -e "s|/sys/module|$T/sysmod|g" "$REPO/scripts/xnu-tune-host.sh" > "$T/xnu-tune-host.sh"
mkdir -p "$T/sysmod/xnu/parameters"
echo "$T" > "$T/sysmod/xnu/parameters/disk"
DISK_MIN_FREE_GB=1 /bin/bash "$T/xnu-tune-host.sh" --status > "$T/tune-ok.out" 2>&1; s=$?
check 'xnu-tune-host.sh --status reports disk_free_gb and disk_warn=0 when above threshold' \
  eval '[ "$s" = 0 ] && grep -qE "disk_free_gb=[0-9]+ disk_warn=0$" "$T/tune-ok.out"'
DISK_MIN_FREE_GB=9999999 /bin/bash "$T/xnu-tune-host.sh" --status > "$T/tune-warn.out" 2>&1; s=$?
check 'xnu-tune-host.sh --status reports disk_warn=1 when below DISK_MIN_FREE_GB' \
  eval '[ "$s" = 0 ] && grep -qE "disk_free_gb=[0-9]+ disk_warn=1$" "$T/tune-warn.out"'

finish
