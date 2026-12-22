#!/bin/bash
# Surface Pro 12" (Snapdragon X1P-42-100): put the rEFInd boot payload, the
# device tree and the UKI on the ISO.
#
# The working directory is the image root, so this is kernel-surface's own copy,
# under a directory named for the kernel version because that package is
# installonly. config.sh has already failed the build if it is not there.
# The Live ISO boots through rEFInd rather than GRUB so the boot menu can be
# used with the touchscreen (rEFInd: "enable_touch true").
#
# rEFInd 0.14 cannot load a device tree (no devicetree option, and nothing in
# refind.conf can install an EFI configuration table), while this board's
# kernel is an unsigned EFI stub that needs the external
# x1p42100-microsoft-sp12in.dtb.  So the menu entries boot a UKI built in
# config.sh.

set -euo pipefail

target="${1:-}"
case "$target" in
	iso:*) media_dir="${target#iso:}" ;;
	*)
		echo "surface-editbootconfig: expected an iso: target, got '${target}'" >&2
		exit 1
		;;
esac

root_dir="$(pwd)"
dtb_name=x1p42100-microsoft-sp12in.dtb

dtb_src=$(ls -1 usr/lib/surface-dtb/*/"${dtb_name}" 2>/dev/null | sort -V | tail -n1)
if [[ -z "${dtb_src}" ]]; then
	echo "surface-editbootconfig: no ${dtb_name} under usr/lib/surface-dtb/ in the image root" >&2
	exit 1
fi

# ${bootpath} in the GRUB template is /boot/<kiwi platform name>/loader. Read
# the directory back off the media tree rather than recomputing that name, so
# the dtb cannot end up somewhere the GRUB config does not look.
loader_dirs=("${media_dir}"/boot/*/loader)
if [[ ${#loader_dirs[@]} -ne 1 || ! -d "${loader_dirs[0]}" ]]; then
	echo "surface-editbootconfig: expected one ${media_dir}/boot/*/loader, found ${#loader_dirs[@]}" >&2
	exit 1
fi
loader_dir="${loader_dirs[0]}"
loader_rel="${loader_dir#"${media_dir}"}"

# Plain-file dtb next to the kernel, as before, as GRUB2 fallback (for Ventoy)
# would still need it.
install -Dm644 "${dtb_src}" "${loader_dir}/${dtb_name}"

#----------------------------------------------------------------------------
# Copy kernel command lines and menu labels from kiwi's generated GRUB config
#----------------------------------------------------------------------------
grub_cfg=""
for candidate in "${media_dir}/boot/grub2/grub.cfg" "${media_dir}/boot/grub/grub.cfg"; do
	if [[ -f "${candidate}" ]]; then
		grub_cfg="${candidate}"
		break
	fi
done
if [[ -z "${grub_cfg}" ]]; then
	echo "surface-editbootconfig: no grub.cfg under ${media_dir}/boot/grub{,2}/" >&2
	exit 1
fi

mapfile -t titles < <(sed -n 's/^[[:space:]]*menuentry[[:space:]]*"\([^"]*\)".*/\1/p' "${grub_cfg}")
mapfile -t options < <(sed -n 's/^[[:space:]]*linux[[:space:]]*[^[:space:]]*[[:space:]]*//p' "${grub_cfg}")
basicgfx=$(sed -n 's/^[[:space:]]*set[[:space:]]*basicgfx="\([^"]*\)".*/\1/p' "${grub_cfg}" | head -n1)
timeout=$(sed -n 's/^[[:space:]]*set[[:space:]]*timeout="\{0,1\}\([0-9]\{1,\}\)"\{0,1\}.*/\1/p' "${grub_cfg}" | head -n1)
default_index=$(sed -n 's/^[[:space:]]*set[[:space:]]*default="\{0,1\}\([0-9]\{1,\}\)"\{0,1\}.*/\1/p' "${grub_cfg}" | head -n1)

if [[ ${#titles[@]} -ne 3 || ${#options[@]} -ne 3 || -z "${basicgfx}" ]]; then
	echo "surface-editbootconfig: unexpected menu layout in ${grub_cfg} (titles=${#titles[@]} options=${#options[@]})" >&2
	exit 1
fi

for i in 0 1 2; do
	# Substitute the one GRUB variable the template leaves for run time.
	options[i]="${options[i]//\$\{basicgfx\}/${basicgfx}}"
	if [[ "${options[i]}" == *'$'* ]]; then
		echo "surface-editbootconfig: unresolved GRUB variable in menu entry $((i + 1)): ${options[i]}" >&2
		exit 1
	fi
	options[i]=$(printf '%s' "${options[i]}" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//')
done

# The live root label is both the kernel's CDLABEL and the ISO9660 volume name;
# rEFInd needs it as the volume the UKI and its loader are addressed through.
vol_id=$(printf '%s' "${options[0]}" | sed -n 's/.*root=live:CDLABEL=\([^[:space:]]*\).*/\1/p')
if [[ -z "${vol_id}" ]]; then
	echo "surface-editbootconfig: no root=live:CDLABEL= in '${options[0]}'" >&2
	exit 1
fi

# Mirror the GRUB default.
default_title="${titles[0]}"
case "${default_index:-0}" in
	0) default_title="${titles[0]}" ;;
	1) default_title="${titles[1]}" ;;
	2) default_title="${titles[2]}" ;;
esac

#----------------------------------------------------------------------------
# EFI system partition payload: rEFInd instead of GRUB
#----------------------------------------------------------------------------
# kiwi synced the image root's /boot/efi into the media tree and copied its
# chosen grub loader as EFI/BOOT/bootaa64.efi (the gcdaa64.efi copy config.sh
# places there).  Wipe that so the embedded FAT image contains only rEFInd.
refind_src="${root_dir}/usr/share/rEFInd/refind"
if [[ ! -f "${refind_src}/refind_aa64.efi" || ! -f "${refind_src}/drivers_aa64/iso9660_aa64.efi" || ! -d "${refind_src}/icons" ]]; then
	echo "surface-editbootconfig: rEFInd files missing under ${refind_src} (is the rEFInd package installed?)" >&2
	exit 1
fi

esp_dir="${media_dir}/EFI/BOOT"
rm -rf "${media_dir}/EFI/fedora" "${esp_dir}"
mkdir -p "${esp_dir}"
install -Dm644 "${refind_src}/refind_aa64.efi" "${esp_dir}/bootaa64.efi"
install -Dm644 "${refind_src}/drivers_aa64/iso9660_aa64.efi" "${esp_dir}/drivers_aa64/iso9660_aa64.efi"
cp -a "${refind_src}/icons" "${esp_dir}/icons"

#----------------------------------------------------------------------------
# UKI from config.sh, and refind.conf
#----------------------------------------------------------------------------
# config.sh built the UKI (kernel + live initrd + dtb, no .cmdline) into the
# image root's /boot. Do not ship it in the root filesystem image as well.
uki_src="${root_dir}/boot/surface-live.efi"
if [[ ! -f "${uki_src}" ]]; then
	echo "surface-editbootconfig: no UKI at ${uki_src} (did the config.sh Live block run?)" >&2
	exit 1
fi
install -Dm644 "${uki_src}" "${loader_dir}/surface-live.efi"
rm -f "${uki_src}"

{
	printf '# Generated by surface-editbootconfig.sh -- do not edit.\n'
	printf '# Menu entries/options mirror grub-arm.cfg.iso-template and the\n'
	printf '# command lines kiwi wrote into /boot/grub2/grub.cfg.\n'
	printf '\n'
	printf 'timeout %s\n' "${timeout:-10}"
	# Surface Pro 12": rEFInd must not write its vars to the ESP as it is covered
	# by media check.
	printf 'use_nvram true\n'
	printf '# Surface Pro 12": select boot entries by touch, the point of\n'
	printf '# booting through rEFInd here.\n'
	printf 'enable_touch true\n'
	printf '# Only the explicit entries below: no firmware/ESP/discovered tags.\n'
	printf 'scanfor manual\n'
	printf 'showtools about,reboot,shutdown,firmware\n'
	printf 'default_selection "%s"\n' "${default_title}"
	printf '\n'
	printf 'menuentry "%s" {\n' "${titles[0]}"
	printf '\ticon /EFI/BOOT/icons/os_fedora.png\n'
	printf '\tvolume "%s"\n' "${vol_id}"
	printf '\tloader %s/surface-live.efi\n' "${loader_rel}"
	printf '\toptions "%s"\n' "${options[0]}"
	printf '}\n'
	printf '\n'
	printf 'menuentry "%s" {\n' "${titles[1]}"
	printf '\ticon /EFI/BOOT/icons/os_fedora.png\n'
	printf '\tvolume "%s"\n' "${vol_id}"
	printf '\tloader %s/surface-live.efi\n' "${loader_rel}"
	printf '\toptions "%s"\n' "${options[1]}"
	printf '}\n'
	printf '\n'
	printf 'menuentry "%s" {\n' "${titles[2]}"
	printf '	icon /EFI/BOOT/icons/os_hwtest.png\n'
	printf '	volume "%s"\n' "${vol_id}"
	printf '	loader %s/surface-live.efi\n' "${loader_rel}"
	printf '	options "%s"\n' "${options[2]}"
	printf '}\n'
} > "${esp_dir}/refind.conf"

echo "surface-editbootconfig: staged rEFInd, UKI and ${dtb_name} for '${vol_id}'"
