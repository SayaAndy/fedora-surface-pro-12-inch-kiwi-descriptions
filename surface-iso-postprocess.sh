#!/bin/bash
# Surface Pro 12": keep the built Live ISO byte-stable across boots so its
# implanted isomd5 media check (rd.live.check) keeps passing.
#
# The Live ISO ships its ESP as a writable FAT partition *inside* the ISO
# image (GPT partition 2, also the El Torito EFI boot image), so any boot-time
# write to the ESP changes bytes covered by implantisomd5's checksum.  Two
# things wrote there:
#
#  * rEFInd: with "use_nvram false" it stores PreviousBoot (and other rEFInd
#    variables) in EFI/BOOT/vars/ on the ESP.  refind.conf now sets
#    "use_nvram true", so rEFInd only uses EFI variables.
#  * systemd-stub (the UKI's stub): it creates/refreshes \loader\random-seed
#    on the ESP on every boot.  It skips that when \loader\random-seed exists
#    with the EFI read-only attribute set (the documented switch for
#    pre-built OS images; see src/boot/random-seed.c in systemd).
#
# kiwi only copies EFI/ from the media tree into the embedded FAT image (and
# editbootconfig runs before that image exists), so \loader\random-seed cannot
# be staged from the description tree.  kiwi-build calls this script after a
# successful ISO build: it adds the read-only seed file to the embedded FAT
# in place and re-runs implantisomd5 so the checksum matches the new bytes.
#
# Usage: surface-iso-postprocess.sh <output-dir>-build | <path-to.iso>

set -euo pipefail

target="${1:-}"
if [[ -z "${target}" ]]; then
	echo "usage: $0 <build-dir-or-iso>" >&2
	exit 2
fi

if [[ -d "${target}" ]]; then
	isos=()
	while IFS= read -r -d '' iso; do
		isos+=("${iso}")
	done < <(find "${target}" -maxdepth 1 -type f -name '*.iso' -print0)
else
	isos=("${target}")
fi

if [[ ${#isos[@]} -ne 1 ]]; then
	echo "surface-iso-postprocess: expected exactly one ISO, found ${#isos[@]} in ${target}" >&2
	exit 1
fi
iso="${isos[0]}"

for tool in python3 dd mmd mdir mcopy mattrib implantisomd5 checkisomd5; do
	if ! command -v "${tool}" >/dev/null; then
		echo "surface-iso-postprocess: required tool '${tool}' not found" >&2
		exit 1
	fi
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/surface-iso-postprocess.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT

# Locate the EFI System partition in the ISO's GPT (kiwi/xorriso appends the
# FAT ESP as partition 2 named Appended2, type EFI System).
python3 - "${iso}" > "${tmp}/gpt" <<'PY'
import struct
import sys

ESP_TYPE = bytes.fromhex("28732ac11ff8d211ba4b00a0c93ec93b")

with open(sys.argv[1], "rb") as f:
    f.seek(512)
    hdr = f.read(92)
    if hdr[:8] != b"EFI PART":
        sys.exit("surface-iso-postprocess: no GPT header in ISO")
    entry_lba = struct.unpack_from("<Q", hdr, 72)[0]
    num_entries = struct.unpack_from("<I", hdr, 80)[0]
    entry_size = struct.unpack_from("<I", hdr, 84)[0]
    f.seek(entry_lba * 512)
    for _ in range(num_entries):
        entry = f.read(entry_size)
        if len(entry) < 128 or entry[:16] == b"\0" * 16:
            continue
        name = entry[56:128].decode("utf-16le").rstrip("\0")
        if entry[:16] == ESP_TYPE or name == "Appended2":
            first_lba, last_lba = struct.unpack_from("<QQ", entry, 32)
            print(first_lba, last_lba - first_lba + 1)
            sys.exit(0)
sys.exit("surface-iso-postprocess: no EFI System partition in ISO GPT")
PY
read -r esp_first_lba esp_sectors < "${tmp}/gpt"

fat="${tmp}/esp.fat"
dd if="${iso}" of="${fat}" bs=512 skip="${esp_first_lba}" count="${esp_sectors}" status=none

# Only touch ISOs from this project's rEFInd payload; leave any other ISO
# built from this description untouched.
if ! mdir -i "${fat}" ::/EFI/BOOT/refind.conf >/dev/null 2>&1; then
	echo "surface-iso-postprocess: ${iso} has no rEFInd ESP payload; not modifying it"
	exit 0
fi

seed="${tmp}/random-seed"
head -c 32 /dev/zero > "${seed}"
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
	touch -d "@${SOURCE_DATE_EPOCH}" "${seed}"
fi

if ! mdir -i "${fat}" ::/loader >/dev/null 2>&1; then
	mmd -i "${fat}" ::/loader
fi
mcopy -o -i "${fat}" "${seed}" ::/loader/random-seed
mattrib -i "${fat}" +r ::/loader/random-seed
if ! mattrib -i "${fat}" ::/loader/random-seed | grep -Eq '(^|[[:space:]])R([[:space:]]|$)'; then
	echo "surface-iso-postprocess: failed to mark ::/loader/random-seed read-only" >&2
	exit 1
fi

dd if="${fat}" of="${iso}" bs=512 seek="${esp_first_lba}" count="${esp_sectors}" conv=notrunc status=none

# The FAT edit changed bytes inside the ISO, so refresh the isomd5 checksum
# that rd.live.check verifies on the device.
implantisomd5 --force "${iso}"
if ! checkisomd5 "${iso}" >/dev/null 2>&1; then
	echo "surface-iso-postprocess: checkisomd5 failed on ${iso} after patching" >&2
	exit 1
fi

echo "surface-iso-postprocess: planted read-only ::/loader/random-seed in the ESP of ${iso} and re-implanted its media check"
