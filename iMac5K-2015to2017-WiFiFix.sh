#!/usr/bin/env bash
#
# iMac-Retina-2015to2017-WiFiFix.sh
#
# Installs / uninstalls a standalone DKMS kernel module that registers the
# standard BRCMFMAC_PDATA_NAME ("brcmfmac") platform device with a board-scoped
# country_codes table for Late 2015 to 2017 Retina iMacs using Broadcom BCM43602
# (PCI 14e4:43ba) with linux-firmware brcmfmac43602-pcie.bin (7.35.177.61):
#
#   - iMac16,2  iMac (Retina 4K, 21.5-inch, Late 2015)
#   - iMac17,1  iMac (Retina 5K, 27-inch, Late 2015)
#   - iMac18,2  iMac (Retina 4K, 21.5-inch, 2017)
#   - iMac18,3  iMac (Retina 5K, 27-inch, 2017)
#
# Designed for Ubuntu (including 26.10; supports both initramfs-tools and
# dracut) and auto-rebuilds via DKMS on kernel upgrades. Automatically migrates
# any earlier brcmfmac-imac17-1-pdata installation on upgrade or uninstall.
#
# Usage:
#   sudo ./iMac-Retina-2015to2017-WiFiFix.sh [--nvram /path/to/nvram.txt] [--force]
#   sudo ./iMac-Retina-2015to2017-WiFiFix.sh uninstall
#   sudo ./iMac-Retina-2015to2017-WiFiFix.sh status

set -euo pipefail

PKG_NAME="brcmfmac-imac-pdata"
PKG_VER="1.1.0"
MOD_NAME="brcmfmac_imac_pdata"

# Previous single-model package name, automatically cleaned up on install/uninstall.
LEGACY_PKG_NAME="brcmfmac-imac17-1-pdata"
LEGACY_MOD_NAME="brcmfmac_imac17_1_pdata"

SRC_DIR="/usr/src/${PKG_NAME}-${PKG_VER}"
STATE_DIR="/var/lib/${PKG_NAME}"
LEGACY_STATE_DIR="/var/lib/${LEGACY_PKG_NAME}"
MODPROBE_CONF="/etc/modprobe.d/${PKG_NAME}.conf"
MODLOAD_CONF="/etc/modules-load.d/${PKG_NAME}.conf"
DRACUT_CONF="/etc/dracut.conf.d/${PKG_NAME}.conf"
FW_DIR="/lib/firmware/brcm"
GENERIC_NVRAM="${FW_DIR}/brcmfmac43602-pcie.txt"

SUPPORTED_MODELS=(
    "iMac16,2"
    "iMac17,1"
    "iMac18,2"
    "iMac18,3"
)

# Verified iMac-specific Apple PCI subsystem device IDs for BCM43602 (14e4:43ba).
VERIFIED_SUBSYS_IDS=(
    "014a"
)

DETECTED_PCI_SLOT=""
DETECTED_SUBSYS_VID=""
DETECTED_SUBSYS_DID=""
DETECTED_DMI_VENDOR=""
DETECTED_DMI_PRODUCT=""

usage() {
    cat <<EOF
Usage:
  sudo $0 [--nvram /path/to/brcmfmac43602-pcie.txt] [--force]
  sudo $0 uninstall
  sudo $0 status

Supported models (Broadcom BCM43602, PCI 14e4:43ba):
  - iMac16,2  (Retina 4K, 21.5-inch, Late 2015)
  - iMac17,1  (Retina 5K, 27-inch, Late 2015)
  - iMac18,2  (Retina 4K, 21.5-inch, 2017)
  - iMac18,3  (Retina 5K, 27-inch, 2017)

Options:
  (no action), install, --install
                          Build, install via DKMS, configure boot/initramfs, and reload brcmfmac (default)
  uninstall, --uninstall  Unload safely, remove DKMS/configs, rebuild initramfs, and reload stock brcmfmac
  status, --status        Show detected hardware, DKMS, module, regulatory domain, and VHT80 status
  --nvram FILE            Install FILE to ${GENERIC_NVRAM} (backing up any existing file)
  --force                 Bypass DMI/PCI check and persist module option force=1 (e.g. spoofed OCLP DMI)
  -h, --help              Show this help message
EOF
}

require_root() {
    if [[ ${EUID} -ne 0 ]]; then
        echo "Error: this command must be run as root (use sudo)." >&2
        exit 1
    fi
}

log() {
    printf '[%s] %s\n' "${PKG_NAME}" "$*"
}

warn() {
    printf '[%s] WARNING: %s\n' "${PKG_NAME}" "$*" >&2
}

read_dmi_info() {
    DETECTED_DMI_VENDOR=""
    DETECTED_DMI_PRODUCT=""
    if [[ -r /sys/class/dmi/id/sys_vendor ]]; then
        DETECTED_DMI_VENDOR="$(</sys/class/dmi/id/sys_vendor)"
    fi
    if [[ -r /sys/class/dmi/id/product_name ]]; then
        DETECTED_DMI_PRODUCT="$(</sys/class/dmi/id/product_name)"
    fi
}

is_supported_dmi_model() {
    local model
    [[ "${DETECTED_DMI_VENDOR}" == "Apple Inc." ]] || return 1
    for model in "${SUPPORTED_MODELS[@]}"; do
        [[ "${DETECTED_DMI_PRODUCT}" == "${model}" ]] && return 0
    done
    return 1
}

is_verified_imac_subsys() {
    local sid
    [[ "${DETECTED_SUBSYS_VID}" == "106b" ]] || return 1
    for sid in "${VERIFIED_SUBSYS_IDS[@]}"; do
        [[ "${DETECTED_SUBSYS_DID}" == "${sid}" ]] && return 0
    done
    return 1
}

find_bcm43602_pci() {
    DETECTED_PCI_SLOT=""
    DETECTED_SUBSYS_VID=""
    DETECTED_SUBSYS_DID=""
    local dev vid did svid sdid norm_svid norm_sdid
    for dev in /sys/bus/pci/devices/*; do
        [[ -r "${dev}/vendor" && -r "${dev}/device" ]] || continue
        vid="$(<"${dev}/vendor")"
        did="$(<"${dev}/device")"
        if [[ "${vid,,}" == "0x14e4" && "${did,,}" == "0x43ba" ]]; then
            svid="$(cat "${dev}/subsystem_vendor" 2>/dev/null || echo "0x0000")"
            sdid="$(cat "${dev}/subsystem_device" 2>/dev/null || echo "0x0000")"
            if [[ "${svid}" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
                printf -v norm_svid '%04x' "$((svid))"
            else
                norm_svid="0000"
            fi
            if [[ "${sdid}" =~ ^0[xX][0-9a-fA-F]+$ ]]; then
                printf -v norm_sdid '%04x' "$((sdid))"
            else
                norm_sdid="0000"
            fi

            # Prefer an Apple-subsystem BCM43602 if more than one exists.
            if [[ -z "${DETECTED_PCI_SLOT}" || "${norm_svid}" == "106b" ]]; then
                DETECTED_PCI_SLOT="$(basename "${dev}")"
                DETECTED_SUBSYS_VID="${norm_svid}"
                DETECTED_SUBSYS_DID="${norm_sdid}"
                [[ "${norm_svid}" == "106b" ]] && return 0
            fi
        fi
    done
    [[ -n "${DETECTED_PCI_SLOT}" ]]
}

check_supported_hardware() {
    local force_install="${1:-0}"
    read_dmi_info
    local has_43602=0
    if find_bcm43602_pci; then
        has_43602=1
    fi

    if (( has_43602 )) && { is_supported_dmi_model || is_verified_imac_subsys; }; then
        log "Detected supported iMac: ${DETECTED_DMI_VENDOR:-unknown} ${DETECTED_DMI_PRODUCT:-unknown} (PCI ${DETECTED_PCI_SLOT}, 14e4:43ba subsys ${DETECTED_SUBSYS_VID}:${DETECTED_SUBSYS_DID})"
        return 0
    fi

    if (( force_install )); then
        warn "Hardware check bypassed via --force (DMI: '${DETECTED_DMI_VENDOR:-unknown}' / '${DETECTED_DMI_PRODUCT:-unknown}', BCM43602 present: ${has_43602})."
        return 0
    fi

    if (( ! has_43602 )); then
        echo "Error: Broadcom BCM43602 (PCI 14e4:43ba) not detected on this system." >&2
        echo "       Detected DMI: '${DETECTED_DMI_VENDOR:-unknown}' / '${DETECTED_DMI_PRODUCT:-unknown}'." >&2
        echo "       This fix only applies to Late 2015–2017 Retina iMacs with BCM43602" >&2
        echo "       (iMac16,2, iMac17,1, iMac18,2, iMac18,3). Note: iMac15,1 uses BCM4360" >&2
        echo "       and iMacPro1,1 uses BCM4364, which are not compatible with this module." >&2
        exit 1
    fi

    echo "Error: BCM43602 (14e4:43ba, subsys ${DETECTED_SUBSYS_VID}:${DETECTED_SUBSYS_DID}) found, but DMI" >&2
    echo "       '${DETECTED_DMI_VENDOR:-unknown}' / '${DETECTED_DMI_PRODUCT:-unknown}' is not a supported Late 2015–2017 Retina iMac" >&2
    echo "       (iMac16,2, iMac17,1, iMac18,2, iMac18,3)." >&2
    echo "       If this is one of those iMacs booted with a spoofed SMBIOS (e.g. OpenCore/OCLP)," >&2
    echo "       re-run with --force." >&2
    exit 1
}

rebuild_initramfs() {
    local kver="${1:-$(uname -r)}"
    if command -v update-initramfs >/dev/null 2>&1; then
        log "Rebuilding initramfs for ${kver} via update-initramfs..."
        update-initramfs -u -k "${kver}"
    elif command -v dracut >/dev/null 2>&1; then
        log "Rebuilding initramfs for ${kver} via dracut..."
        if [[ -e "/boot/initrd.img-${kver}" ]]; then
            dracut --force "/boot/initrd.img-${kver}" "${kver}"
        else
            dracut --force --kver "${kver}"
        fi
    else
        warn "Neither update-initramfs nor dracut found; skipping initramfs rebuild."
    fi
}

ensure_build_deps() {
    local kver
    kver="$(uname -r)"
    local pkgs=()

    command -v dkms >/dev/null 2>&1 || pkgs+=(dkms)
    command -v make >/dev/null 2>&1 || pkgs+=(build-essential)
    command -v gcc  >/dev/null 2>&1 || pkgs+=(build-essential)

    if [[ ! -d "/lib/modules/${kver}/build" ]]; then
        pkgs+=("linux-headers-${kver}")
    fi

    # Ensure future Ubuntu kernel upgrades automatically pull matching headers
    # so DKMS autoinstall succeeds unattended.
    if [[ "${kver}" == *-generic ]] && ! dpkg -s linux-headers-generic >/dev/null 2>&1; then
        pkgs+=(linux-headers-generic)
    fi

    if (( ${#pkgs[@]} > 0 )); then
        log "Installing build dependencies: ${pkgs[*]}"
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
    fi

    if [[ ! -d "/lib/modules/${kver}/build" ]]; then
        echo "Error: kernel headers directory /lib/modules/${kver}/build still not found." >&2
        exit 1
    fi
}

migrate_legacy_state() {
    mkdir -p "${STATE_DIR}"
    if [[ -d "${LEGACY_STATE_DIR}" ]]; then
        local f
        for f in created_symlink nvram.backup installed_nvram; do
            if [[ -e "${LEGACY_STATE_DIR}/${f}" && ! -e "${STATE_DIR}/${f}" ]]; then
                mv -f "${LEGACY_STATE_DIR}/${f}" "${STATE_DIR}/${f}"
                log "Migrated state file '${f}' from ${LEGACY_PKG_NAME}"
            fi
        done
    fi
}

ensure_nvram() {
    local nvram_src="${1:-}"
    mkdir -p "${STATE_DIR}"

    if [[ -n "${nvram_src}" ]]; then
        if [[ ! -f "${nvram_src}" ]]; then
            echo "Error: --nvram file not found: ${nvram_src}" >&2
            exit 1
        fi
        mkdir -p "${FW_DIR}"
        if [[ -e "${GENERIC_NVRAM}" && ! -L "${GENERIC_NVRAM}" && ! -e "${STATE_DIR}/nvram.backup" ]]; then
            cp -a "${GENERIC_NVRAM}" "${STATE_DIR}/nvram.backup"
            log "Backed up existing ${GENERIC_NVRAM} to ${STATE_DIR}/nvram.backup"
        fi
        install -m 0644 "${nvram_src}" "${GENERIC_NVRAM}"
        echo "${GENERIC_NVRAM}" > "${STATE_DIR}/installed_nvram"
        log "Installed NVRAM calibration file to ${GENERIC_NVRAM}"
        return
    fi

    # Note: When brcmfmac matches platform_data in common.c, it skips
    # brcmf_dmi_probe() so settings->board_type is NULL and it requests
    # brcmfmac43602-pcie.txt instead of brcmfmac43602-pcie.Apple Inc.-iMac*.txt.
    # If only the DMI-named file exists, create a managed symlink so calibration
    # continues to load cleanly.
    local ext
    for ext in "" ".zst" ".xz"; do
        if [[ -e "${GENERIC_NVRAM}${ext}" ]]; then
            log "Found generic NVRAM file: ${GENERIC_NVRAM}${ext}"
            return
        fi
    done

    read_dmi_info
    if is_supported_dmi_model; then
        local dmi_base="${FW_DIR}/brcmfmac43602-pcie.${DETECTED_DMI_VENDOR}-${DETECTED_DMI_PRODUCT}.txt"
        for ext in "" ".zst" ".xz"; do
            if [[ -e "${dmi_base}${ext}" ]]; then
                if [[ -L "${GENERIC_NVRAM}${ext}" && ! -e "${GENERIC_NVRAM}${ext}" ]]; then
                    rm -f "${GENERIC_NVRAM}${ext}"
                fi
                ln -s "$(basename "${dmi_base}${ext}")" "${GENERIC_NVRAM}${ext}"
                echo "${GENERIC_NVRAM}${ext}" > "${STATE_DIR}/created_symlink"
                log "Created NVRAM symlink ${GENERIC_NVRAM}${ext} -> $(basename "${dmi_base}${ext}")"
                return
            fi
        done
    else
        # Fallback if DMI is spoofed (e.g. OpenCore/OCLP): only auto-link if
        # unambiguously one supported Retina iMac DMI NVRAM file is present.
        local model candidate found_path="" found_ext="" count=0
        for model in "${SUPPORTED_MODELS[@]}"; do
            for ext in "" ".zst" ".xz"; do
                candidate="${FW_DIR}/brcmfmac43602-pcie.Apple Inc.-${model}.txt${ext}"
                if [[ -e "${candidate}" ]]; then
                    found_path="${candidate}"
                    found_ext="${ext}"
                    count=$((count + 1))
                fi
            done
        done
        if (( count == 1 )); then
            if [[ -L "${GENERIC_NVRAM}${found_ext}" && ! -e "${GENERIC_NVRAM}${found_ext}" ]]; then
                rm -f "${GENERIC_NVRAM}${found_ext}"
            fi
            ln -s "$(basename "${found_path}")" "${GENERIC_NVRAM}${found_ext}"
            echo "${GENERIC_NVRAM}${found_ext}" > "${STATE_DIR}/created_symlink"
            log "Created NVRAM symlink ${GENERIC_NVRAM}${found_ext} -> $(basename "${found_path}")"
            return
        fi
    fi

    warn "No BCM43602 NVRAM file found at ${GENERIC_NVRAM} (or DMI-specific Apple Inc.-iMac*.txt)."
    warn "Because brcmfmac platform_data bypasses DMI board_type lookup, install your"
    warn "iMac's NVRAM to ${GENERIC_NVRAM} (or rerun with --nvram /path/to/file.txt)."
}

write_module_sources() {
    rm -rf "${SRC_DIR}"
    mkdir -p "${SRC_DIR}"

    cat > "${SRC_DIR}/${MOD_NAME}.c" <<'EOF'
// SPDX-License-Identifier: Dual BSD/GPL
/*
 * Platform data for Late 2015 to 2017 Apple Retina iMacs using Broadcom
 * BCM43602 (PCI 14e4:43ba) with linux-firmware brcmfmac43602-pcie.bin
 * (7.35.177.61):
 *   - iMac16,2  (Retina 4K, 21.5-inch, Late 2015)
 *   - iMac17,1  (Retina 5K, 27-inch, Late 2015)
 *   - iMac18,2  (Retina 4K, 21.5-inch, 2017)
 *   - iMac18,3  (Retina 5K, 27-inch, 2017)
 *
 * Registers the standard BRCMFMAC_PDATA_NAME ("brcmfmac") platform device with
 * country_codes mappings so stock brcmfmac selects VHT80-capable firmware
 * country revisions without modifying or rebuilding brcmfmac.ko.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/types.h>
#include <linux/dmi.h>
#include <linux/err.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/overflow.h>
#include <linux/pci.h>
#include <linux/platform_device.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/platform_data/brcmfmac.h>

#define BRCM_CC_43602_CHIP_ID	43602

#define APPLE_PCI_VENDOR_ID	0x106b
#define BRCM_PCI_VENDOR_ID	0x14e4
#define BCM43602_PCI_DEVICE_ID	0x43ba

static bool force;
module_param(force, bool, 0444);
MODULE_PARM_DESC(force, "Register platform data even if a supported 2015-2017 Retina iMac with BCM43602 is not detected");

static const char * const imac_retina_models[] = {
	"iMac16,2",	/* iMac (Retina 4K, 21.5-inch, Late 2015) */
	"iMac17,1",	/* iMac (Retina 5K, 27-inch, Late 2015) */
	"iMac18,2",	/* iMac (Retina 4K, 21.5-inch, 2017) */
	"iMac18,3",	/* iMac (Retina 5K, 27-inch, 2017) */
};

/*
 * Verified iMac-specific Apple PCI subsystem device IDs for BCM43602
 * (14e4:43ba). Used as a fallback if a bootloader (e.g. OpenCore/OCLP)
 * spoofs the SMBIOS/DMI product name when booting Linux.
 */
static const u16 imac_bcm43602_subsys_ids[] = {
	0x014a,		/* Apple BCM943602CDP (verified on iMac17,1) */
};

/*
 * Country-code revision table for linux-firmware brcmfmac43602-pcie.bin
 * (7.35.177.61).
 *
 * Note: When country_codes is provided, brcmfmac only translates countries
 * listed in this table.
 */
static const struct brcmfmac_pd_cc_entry imac_cc_entries[] = {
	/* EU / EEA / EFTA (ETSI VHT80) */
	{ .iso3166 = "AT", .cc = "AT", .rev = 2 },
	{ .iso3166 = "BE", .cc = "BE", .rev = 2 },
	{ .iso3166 = "BG", .cc = "BG", .rev = 2 },
	{ .iso3166 = "CH", .cc = "CH", .rev = 2 },
	{ .iso3166 = "CY", .cc = "CY", .rev = 2 },
	{ .iso3166 = "CZ", .cc = "CZ", .rev = 2 },
	{ .iso3166 = "DE", .cc = "DE", .rev = 2 },
	{ .iso3166 = "DK", .cc = "DK", .rev = 2 },
	{ .iso3166 = "EE", .cc = "EE", .rev = 2 },
	{ .iso3166 = "ES", .cc = "ES", .rev = 2 },
	{ .iso3166 = "FI", .cc = "FI", .rev = 2 },
	{ .iso3166 = "FR", .cc = "FR", .rev = 2 },
	{ .iso3166 = "GB", .cc = "GB", .rev = 2 },
	{ .iso3166 = "GR", .cc = "GR", .rev = 2 },
	{ .iso3166 = "HR", .cc = "HR", .rev = 2 },
	{ .iso3166 = "HU", .cc = "HU", .rev = 2 },
	{ .iso3166 = "IE", .cc = "IE", .rev = 2 },
	{ .iso3166 = "IS", .cc = "IS", .rev = 2 },
	{ .iso3166 = "IT", .cc = "IT", .rev = 2 },
	{ .iso3166 = "LI", .cc = "LI", .rev = 2 },
	{ .iso3166 = "LT", .cc = "LT", .rev = 2 },
	{ .iso3166 = "LU", .cc = "LU", .rev = 2 },
	{ .iso3166 = "LV", .cc = "LV", .rev = 2 },
	{ .iso3166 = "MT", .cc = "MT", .rev = 2 },
	{ .iso3166 = "NL", .cc = "NL", .rev = 2 },
	{ .iso3166 = "NO", .cc = "NO", .rev = 2 },
	{ .iso3166 = "PL", .cc = "PL", .rev = 2 },
	{ .iso3166 = "PT", .cc = "PT", .rev = 2 },
	{ .iso3166 = "RO", .cc = "RO", .rev = 2 },
	{ .iso3166 = "SE", .cc = "SE", .rev = 2 },
	{ .iso3166 = "SI", .cc = "SI", .rev = 2 },
	{ .iso3166 = "SK", .cc = "SK", .rev = 2 },

	/* Other ETSI VHT80 regions */
	{ .iso3166 = "AD", .cc = "AD", .rev = 0 },
	{ .iso3166 = "BY", .cc = "BY", .rev = 1 },
	{ .iso3166 = "SM", .cc = "SM", .rev = 0 },
	{ .iso3166 = "TR", .cc = "TR", .rev = 1 },
	{ .iso3166 = "ZA", .cc = "ZA", .rev = 1 },
	{ .iso3166 = "EU", .cc = "EU", .rev = 13 },

	/* Other VHT80-capable countries */
	{ .iso3166 = "AE", .cc = "AE", .rev = 2 },
	{ .iso3166 = "AU", .cc = "AU", .rev = 2 },
	{ .iso3166 = "BR", .cc = "BR", .rev = 1 },
	{ .iso3166 = "HK", .cc = "HK", .rev = 1 },
	{ .iso3166 = "IL", .cc = "IL", .rev = 1 },
	{ .iso3166 = "NZ", .cc = "NZ", .rev = 1 },
	{ .iso3166 = "SA", .cc = "SA", .rev = 1 },
	{ .iso3166 = "SG", .cc = "SG", .rev = 1 },

	/* North America (VHT80) */
	{ .iso3166 = "CA", .cc = "CA", .rev = 1 },
	{ .iso3166 = "US", .cc = "US", .rev = 0 },
};

static struct platform_device *imac_pdev;
static struct brcmfmac_pd_cc *imac_cc;
static bool pdata_ref_held;

/*
 * Hold a module reference while brcmfmac is bound to our platform device so
 * this module cannot be unloaded (freeing imac_cc) before brcmfmac is unloaded.
 */
static void imac_power_on(void)
{
	if (!pdata_ref_held && try_module_get(THIS_MODULE))
		pdata_ref_held = true;
}

static void imac_power_off(void)
{
	if (pdata_ref_held) {
		pdata_ref_held = false;
		module_put(THIS_MODULE);
	}
}

static bool imac_retina_hardware_present(const char **matched_model,
					 u16 *subsys_vid, u16 *subsys_did)
{
	struct pci_dev *pdev;
	size_t i;

	if (dmi_match(DMI_SYS_VENDOR, "Apple Inc.")) {
		for (i = 0; i < ARRAY_SIZE(imac_retina_models); i++) {
			if (!dmi_match(DMI_PRODUCT_NAME, imac_retina_models[i]))
				continue;

			pdev = pci_get_device(BRCM_PCI_VENDOR_ID,
					      BCM43602_PCI_DEVICE_ID, NULL);
			if (!pdev)
				return false;

			*matched_model = imac_retina_models[i];
			*subsys_vid = pdev->subsystem_vendor;
			*subsys_did = pdev->subsystem_device;
			pci_dev_put(pdev);
			return true;
		}
	}

	for (i = 0; i < ARRAY_SIZE(imac_bcm43602_subsys_ids); i++) {
		pdev = pci_get_subsys(BRCM_PCI_VENDOR_ID, BCM43602_PCI_DEVICE_ID,
				      APPLE_PCI_VENDOR_ID,
				      imac_bcm43602_subsys_ids[i], NULL);
		if (pdev) {
			*matched_model = "Apple iMac (PCI subsys match)";
			*subsys_vid = pdev->subsystem_vendor;
			*subsys_did = pdev->subsystem_device;
			pci_dev_put(pdev);
			return true;
		}
	}

	return false;
}

static int __init brcmfmac_imac_pdata_init(void)
{
	struct brcmfmac_platform_data *pdata;
	const char *matched_model = "forced";
	u16 subsys_vid = 0;
	u16 subsys_did = 0;
	size_t cc_size, pdata_size;
	bool detected;
	int ret;

	detected = imac_retina_hardware_present(&matched_model,
						&subsys_vid, &subsys_did);
	if (!detected && !force) {
		pr_info("no supported 2015-2017 Retina iMac (iMac16,2/17,1/18,2/18,3) with BCM43602 (14e4:43ba) detected; skipping (pass force=1 to override)\n");
		return -ENODEV;
	}

	cc_size = struct_size(imac_cc, table, ARRAY_SIZE(imac_cc_entries));
	imac_cc = kzalloc(cc_size, GFP_KERNEL);
	if (!imac_cc)
		return -ENOMEM;

	imac_cc->table_size = ARRAY_SIZE(imac_cc_entries);
	memcpy(imac_cc->table, imac_cc_entries, sizeof(imac_cc_entries));

	pdata_size = struct_size(pdata, devices, 1);
	pdata = kzalloc(pdata_size, GFP_KERNEL);
	if (!pdata) {
		ret = -ENOMEM;
		goto err_free_cc;
	}

	pdata->power_on = imac_power_on;
	pdata->power_off = imac_power_off;
	pdata->device_count = 1;
	pdata->devices[0].id = BRCM_CC_43602_CHIP_ID;
	pdata->devices[0].rev = -1U;
	pdata->devices[0].bus_type = BRCMF_BUSTYPE_PCIE;
	pdata->devices[0].country_codes = imac_cc;

	imac_pdev = platform_device_register_data(NULL, BRCMFMAC_PDATA_NAME,
						  PLATFORM_DEVID_NONE,
						  pdata, pdata_size);
	kfree(pdata);

	if (IS_ERR(imac_pdev)) {
		ret = PTR_ERR(imac_pdev);
		imac_pdev = NULL;
		pr_err("failed to register %s platform device (%d)\n",
		       BRCMFMAC_PDATA_NAME, ret);
		goto err_free_cc;
	}

	if (detected) {
		pr_info("registered %s platform data for %s (BCM43602 14e4:43ba, subsys %04x:%04x, %d country_codes entries)\n",
			BRCMFMAC_PDATA_NAME, matched_model,
			(unsigned int)subsys_vid, (unsigned int)subsys_did,
			imac_cc->table_size);
	} else {
		pr_info("registered %s platform data via force=1 (%d country_codes entries for BCM43602)\n",
			BRCMFMAC_PDATA_NAME, imac_cc->table_size);
	}
	return 0;

err_free_cc:
	kfree(imac_cc);
	imac_cc = NULL;
	return ret;
}

static void __exit brcmfmac_imac_pdata_exit(void)
{
	if (imac_pdev) {
		platform_device_unregister(imac_pdev);
		imac_pdev = NULL;
	}
	kfree(imac_cc);
	imac_cc = NULL;
	pr_info("unregistered %s platform data\n", BRCMFMAC_PDATA_NAME);
}

module_init(brcmfmac_imac_pdata_init);
module_exit(brcmfmac_imac_pdata_exit);

MODULE_AUTHOR("Richard Lane");
MODULE_DESCRIPTION("brcmfmac platform_data country-code mapping for 2015-2017 Apple Retina iMacs (BCM43602)");
MODULE_LICENSE("Dual BSD/GPL");
EOF

    cat > "${SRC_DIR}/Makefile" <<EOF
obj-m += ${MOD_NAME}.o

KVER ?= \$(shell uname -r)
KDIR ?= /lib/modules/\$(KVER)/build

all:
	\$(MAKE) -C \$(KDIR) M=\$(CURDIR) modules

clean:
	\$(MAKE) -C \$(KDIR) M=\$(CURDIR) clean
EOF

    cat > "${SRC_DIR}/dkms.conf" <<EOF
PACKAGE_NAME="${PKG_NAME}"
PACKAGE_VERSION="${PKG_VER}"
BUILT_MODULE_NAME[0]="${MOD_NAME}"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
MAKE[0]="make KVER=\${kernelver}"
CLEAN="make KVER=\${kernelver} clean"
EOF
}

remove_existing_dkms() {
    if ! command -v dkms >/dev/null 2>&1; then
        return
    fi
    local pkg versions ver
    for pkg in "${PKG_NAME}" "${LEGACY_PKG_NAME}"; do
        versions="$(dkms status -m "${pkg}" 2>/dev/null | awk -F'[,/ ]+' -v p="${pkg}" '$1 == p && $2 != "" {print $2}' | sort -u || true)"
        for ver in ${versions}; do
            log "Removing DKMS entry ${pkg}/${ver}..."
            dkms remove -m "${pkg}" -v "${ver}" --all || true
        done
    done
}

cleanup_legacy_files() {
    local found=0
    local path
    for path in \
        "/etc/modprobe.d/${LEGACY_PKG_NAME}.conf" \
        "/etc/modules-load.d/${LEGACY_PKG_NAME}.conf" \
        "/etc/dracut.conf.d/${LEGACY_PKG_NAME}.conf"; do
        if [[ -e "${path}" ]]; then
            rm -f "${path}"
            found=1
        fi
    done

    local dir
    for dir in /usr/src/"${LEGACY_PKG_NAME}"-*; do
        if [[ -e "${dir}" ]]; then
            rm -rf "${dir}"
            found=1
        fi
    done

    if [[ -d "${LEGACY_STATE_DIR}" ]]; then
        rm -rf "${LEGACY_STATE_DIR}"
        found=1
    fi

    if (( found )); then
        log "Cleaned up legacy ${LEGACY_PKG_NAME} files."
    fi
}

is_mod_loaded() {
    [[ -d "/sys/module/$1" ]]
}

rmmod_with_retry() {
    local mod="$1"
    local attempt
    for attempt in 1 2 3 4 5; do
        is_mod_loaded "${mod}" || return 0
        if rmmod "${mod}" 2>/dev/null; then
            return 0
        fi
        sleep 0.5
    done
    is_mod_loaded "${mod}" || return 0
    rmmod "${mod}"
}

unload_modules_safely() {
    # Unload any brcmfmac vendor/holder modules (e.g. brcmfmac_wcc, brcmfmac_bca,
    # brcmfmac_cyw) before brcmfmac, and unload brcmfmac before our platform_data
    # module so brcmfmac releases its platform_data pointer and module refcount.
    if [[ -d /sys/module/brcmfmac/holders ]]; then
        local holder hname
        for holder in /sys/module/brcmfmac/holders/*; do
            [[ -e "${holder}" ]] || continue
            hname="$(basename "${holder}")"
            log "Unloading brcmfmac holder module ${hname}..."
            rmmod_with_retry "${hname}" || return 1
        done
    fi

    if is_mod_loaded brcmfmac; then
        log "Unloading brcmfmac..."
        rmmod_with_retry brcmfmac || return 1
    fi

    local pmod
    for pmod in "${MOD_NAME}" "${LEGACY_MOD_NAME}"; do
        if is_mod_loaded "${pmod}"; then
            log "Unloading ${pmod}..."
            rmmod_with_retry "${pmod}" || return 1
        fi
    done
}

install_boot_configs() {
    local force_install="${1:-0}"
    mkdir -p /etc/modprobe.d /etc/modules-load.d
    cat > "${MODPROBE_CONF}" <<EOF
# Ensure ${MOD_NAME} registers the "brcmfmac" platform_device before brcmfmac loads.
softdep brcmfmac pre: ${MOD_NAME}
EOF
    if (( force_install )); then
        echo "options ${MOD_NAME} force=1" >> "${MODPROBE_CONF}"
    fi

    cat > "${MODLOAD_CONF}" <<EOF
${MOD_NAME}
EOF

    if [[ -d /etc/dracut.conf.d ]] || command -v dracut >/dev/null 2>&1; then
        mkdir -p /etc/dracut.conf.d
        cat > "${DRACUT_CONF}" <<EOF
add_drivers+=" ${MOD_NAME} "
install_items+=" ${MODPROBE_CONF} "
EOF
    fi
}

restore_nvram_state() {
    local sdir="$1"
    [[ -d "${sdir}" ]] || return 0

    if [[ -f "${sdir}/created_symlink" ]]; then
        local sym
        sym="$(cat "${sdir}/created_symlink")"
        if [[ -L "${sym}" ]]; then
            log "Removing installer-created NVRAM symlink: ${sym}"
            rm -f "${sym}"
        fi
    fi

    if [[ -f "${sdir}/nvram.backup" && -f "${sdir}/installed_nvram" ]]; then
        log "Restoring original ${GENERIC_NVRAM} from backup..."
        mv -f "${sdir}/nvram.backup" "${GENERIC_NVRAM}"
    elif [[ -f "${sdir}/installed_nvram" ]]; then
        log "Note: leaving NVRAM file ${GENERIC_NVRAM} in place (remove manually if unwanted)."
    fi
}

do_install() {
    require_root
    local nvram_src="${1:-}"
    local force_install="${2:-0}"
    local kver
    kver="$(uname -r)"

    check_supported_hardware "${force_install}"
    ensure_build_deps
    migrate_legacy_state
    ensure_nvram "${nvram_src}"

    remove_existing_dkms
    cleanup_legacy_files

    log "Writing DKMS module sources to ${SRC_DIR}..."
    write_module_sources
    install_boot_configs "${force_install}"

    log "Registering and building ${PKG_NAME}/${PKG_VER} via DKMS for ${kver}..."
    dkms add -m "${PKG_NAME}" -v "${PKG_VER}"
    dkms build -m "${PKG_NAME}" -v "${PKG_VER}" -k "${kver}"
    dkms install -m "${PKG_NAME}" -v "${PKG_VER}" -k "${kver}"
    depmod -a "${kver}"
    rebuild_initramfs "${kver}"

    # Also build for any other installed kernels that have headers present.
    local kdir other_kver
    for kdir in /lib/modules/*/build; do
        [[ -d "${kdir}" ]] || continue
        other_kver="$(basename "$(dirname "${kdir}")")"
        [[ "${other_kver}" == "${kver}" ]] && continue
        log "Building ${PKG_NAME}/${PKG_VER} for additional installed kernel ${other_kver}..."
        if dkms install -m "${PKG_NAME}" -v "${PKG_VER}" -k "${other_kver}"; then
            depmod -a "${other_kver}"
            rebuild_initramfs "${other_kver}" || warn "Initramfs rebuild failed for ${other_kver} (non-fatal)"
        else
            warn "DKMS build failed for ${other_kver} (non-fatal)"
        fi
    done

    log "Reloading ${MOD_NAME} and brcmfmac..."
    if ! unload_modules_safely; then
        warn "Could not unload active brcmfmac modules live."
        log "DKMS module and boot configs are installed; reboot to activate."
        return 0
    fi

    if ! modprobe "${MOD_NAME}"; then
        warn "Failed to load ${MOD_NAME} (check dmesg; if Secure Boot is enabled, enroll the DKMS MOK key)."
        warn "Reloading stock brcmfmac so Wi-Fi stays available."
        modprobe brcmfmac || true
        exit 1
    fi

    modprobe brcmfmac
    sleep 2

    log "Installation complete."
    do_status || true
}

do_uninstall() {
    require_root
    local kver
    kver="$(uname -r)"
    local needs_reboot=0

    if ! unload_modules_safely; then
        warn "Could not unload active modules live; continuing cleanup (reboot will finish removal)."
        needs_reboot=1
    fi
    remove_existing_dkms

    log "Removing source directory and boot/initramfs configs..."
    rm -rf /usr/src/"${PKG_NAME}"-*
    rm -f "${MODPROBE_CONF}" "${MODLOAD_CONF}" "${DRACUT_CONF}"

    restore_nvram_state "${STATE_DIR}"
    restore_nvram_state "${LEGACY_STATE_DIR}"
    rm -rf "${STATE_DIR}"
    cleanup_legacy_files

    depmod -a "${kver}"
    rebuild_initramfs "${kver}"

    local mdir other_kver
    for mdir in /lib/modules/*; do
        [[ -d "${mdir}" ]] || continue
        other_kver="$(basename "${mdir}")"
        [[ "${other_kver}" == "${kver}" ]] && continue
        [[ -e "/boot/initrd.img-${other_kver}" ]] || continue
        depmod -a "${other_kver}" || true
        rebuild_initramfs "${other_kver}" || warn "Initramfs rebuild failed for ${other_kver} (non-fatal)"
    done

    if (( needs_reboot )); then
        log "Uninstall complete. Please reboot to finish unloading the previous module."
    else
        log "Reloading stock brcmfmac..."
        modprobe brcmfmac || warn "Could not reload brcmfmac automatically; reboot to restore."
        log "Uninstall complete."
    fi
}

do_status() {
    read_dmi_info
    echo "=== Hardware ==="
    echo "DMI: ${DETECTED_DMI_VENDOR:-unknown} / ${DETECTED_DMI_PRODUCT:-unknown}"
    if find_bcm43602_pci; then
        echo "PCI: ${DETECTED_PCI_SLOT} Broadcom BCM43602 [14e4:43ba] (subsys ${DETECTED_SUBSYS_VID}:${DETECTED_SUBSYS_DID})"
    else
        echo "PCI: BCM43602 [14e4:43ba] not detected"
    fi

    echo "=== DKMS status ==="
    if command -v dkms >/dev/null 2>&1; then
        dkms status -m "${PKG_NAME}" || true
        dkms status -m "${LEGACY_PKG_NAME}" 2>/dev/null || true
    else
        echo "dkms not installed"
    fi

    echo "=== Loaded modules (Used >= 1 on ${MOD_NAME} confirms brcmfmac bound to pdata) ==="
    lsmod | grep -E "^(${MOD_NAME}|${LEGACY_MOD_NAME}|brcmfmac(_wcc|_bca|_cyw)?)\b" || echo "(not loaded)"

    echo "=== Kernel log (${MOD_NAME} / brcmfmac) ==="
    dmesg | grep -iE "${MOD_NAME}|${LEGACY_MOD_NAME}|brcmfmac" | tail -n 15 || true

    if command -v iw >/dev/null 2>&1; then
        echo "=== Regulatory domain ==="
        iw reg get | head -n 20 || true
        echo "=== 5240 MHz (ch 48) capability check ==="
        local p drv phy=""
        for p in /sys/class/ieee80211/phy*; do
            [[ -d "${p}" ]] || continue
            drv="$(basename "$(readlink -f "${p}/device/driver" 2>/dev/null || true)")"
            if [[ "${drv}" == "brcmfmac" ]]; then
                phy="$(basename "${p}")"
                break
            fi
            [[ -z "${phy}" ]] && phy="$(basename "${p}")"
        done
        if [[ -n "${phy}" ]]; then
            iw phy "${phy}" channels | grep -A4 '5240' | head -n 6 || true
        else
            iw list | grep -A3 '5240.*MHz' | head -n 6 || true
        fi
    fi
}

main() {
    local action="install"
    local nvram_src=""
    local force_install=0

    if (( $# > 0 )); then
        case "$1" in
            install|--install)
                action="install"
                shift
                ;;
            uninstall|--uninstall)
                action="uninstall"
                shift
                ;;
            status|--status)
                action="status"
                shift
                ;;
            -h|--help|help)
                usage
                exit 0
                ;;
            --nvram|--force)
                action="install"
                ;;
            *)
                echo "Error: unknown option '$1'" >&2
                usage
                exit 1
                ;;
        esac
    fi

    case "${action}" in
        install)
            while (( $# > 0 )); do
                case "$1" in
                    --nvram)
                        [[ $# -ge 2 && -n "${2}" ]] || { echo "Error: --nvram requires a file path." >&2; exit 1; }
                        nvram_src="$2"
                        shift 2
                        ;;
                    --force)
                        force_install=1
                        shift
                        ;;
                    -h|--help)
                        usage
                        exit 0
                        ;;
                    *)
                        echo "Error: unknown option '$1'" >&2
                        usage
                        exit 1
                        ;;
                esac
            done
            do_install "${nvram_src}" "${force_install}"
            ;;
        uninstall)
            if (( $# > 0 )); then
                echo "Error: unexpected arguments for uninstall: $*" >&2
                usage
                exit 1
            fi
            do_uninstall
            ;;
        status)
            if (( $# > 0 )); then
                echo "Error: unexpected arguments for status: $*" >&2
                usage
                exit 1
            fi
            do_status
            ;;
    esac
}

main "$@"
