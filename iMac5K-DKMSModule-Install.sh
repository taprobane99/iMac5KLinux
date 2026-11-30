#!/bin/bash
set -eEuo pipefail

# ==============================================================================
# Helpers & Terminal Styling
# ==============================================================================
if [ -t 1 ]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' BLUE=$'\033[1;34m' GREEN=$'\033[1;32m'
    YELLOW=$'\033[1;33m' RED=$'\033[1;31m' CYAN=$'\033[1;36m' RESET=$'\033[0m'
else
    BOLD="" DIM="" BLUE="" GREEN="" YELLOW="" RED="" CYAN="" RESET=""
fi

EQ=$(printf '%80s' '' | tr ' ' '=')
DA=$(printf '%80s' '' | tr ' ' '-')
TOTAL_STEPS=6
CURRENT_STEP=0
DKMS_NAME="amdgpu-imac5k"
SUDO_PID=""

info()    { echo "  ${BLUE}ℹ${RESET}  $1"; }
success() { echo "  ${GREEN}✔${RESET}  $1"; }
warn()    { echo "  ${YELLOW}⚠${RESET}  $1"; }
error()   { echo "  ${RED}✖${RESET}  $1"; }
df_mb()   { df -Pk "$2" | awk -v c="$1" 'NR==2 {print int($c / 1024)}'; }
confirm() { local a; read -r -p "  $1 [y/N]: " a; [[ "${a}" =~ ^[Yy]$ ]]; }

print_step() {
    (( ++CURRENT_STEP ))
    printf '\n%s\n%s[Step %d/%d] %s%s\n%s\n' \
        "${BLUE}${DA}${RESET}" "${CYAN}${BOLD}" "${CURRENT_STEP}" "${TOTAL_STEPS}" "$1" "${RESET}" "${BLUE}${DA}${RESET}"
}

error_box() {
    local title="$1"; shift
    printf '\n%s\n%s  %s%s\n%s\n' "${RED}${EQ}${RESET}" "${RED}${BOLD}" "$title" "${RESET}" "${RED}${EQ}${RESET}"
    printf '  %s\n' "$@"
    printf '%s\n' "${RED}${EQ}${RESET}"
}

fetch_url() {
    if command -v wget &>/dev/null; then
        wget -qO- --timeout=10 --tries=2 "$1" 2>/dev/null || true
    elif command -v curl &>/dev/null; then
        curl -fsSL --connect-timeout 10 --max-time 15 "$1" 2>/dev/null || true
    else
        error "Neither 'wget' nor 'curl' is installed to query remote versions."
        info "Please run: sudo apt update && sudo apt install wget"
        exit 1
    fi
}

trap '[ -n "${SUDO_PID}" ] && kill "${SUDO_PID}" 2>/dev/null || true' EXIT
trap 'rc=$?; error_box "✖ INSTALLATION STOPPED UNEXPECTEDLY (Line $LINENO, Exit Code $rc)" \
      "Something went wrong during the step above. Your installed kernel has" \
      "not been modified."' ERR

# ==============================================================================
# Pre-Flight Checks
# ==============================================================================
clear 2>/dev/null || true
printf '%s\n%s\n%s\n\n' \
    "${BLUE}${EQ}${RESET}" \
    "${BOLD}                🖥️  5K iMac AMDGPU DKMS Driver Installer                       ${RESET}" \
    "${BLUE}${EQ}${RESET}"

RUNNING_KERNEL="$(uname -r)"
RUNNING_MAJOR_MINOR="$(awk -F. '{print $1"."$2}' <<< "${RUNNING_KERNEL}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

echo "  ${YELLOW}${BOLD}⚠️  IMPORTANT NOTE:${RESET}"
echo "  This builds only the patched ${BOLD}amdgpu${RESET} driver as a DKMS module for your"
echo "  currently running kernel (${CYAN}${RUNNING_KERNEL}${RESET}). If Secure Boot is enabled,"
echo "  ensure your DKMS Machine Owner Key (MOK) is enrolled so the module loads."
echo ""

if [ "${EUID}" -eq 0 ]; then
    error "Please do not run this script with 'sudo' or as root."
    info "Run it normally as your regular user:  ${BOLD}./$(basename "$0")${RESET}"
    exit 1
fi

if [ ! -f /etc/os-release ]; then
    error "Cannot identify OS ('/etc/os-release' is missing). Debian-based distros only."
    exit 1
fi
. /etc/os-release
if [[ ! "${ID:-}" =~ ^(debian|ubuntu|linuxmint)$ && ! "${ID_LIKE:-}" =~ (debian|ubuntu) ]]; then
    error_box "✖ UNSUPPORTED LINUX DISTRIBUTION" \
        "This installer is designed for Debian-based distributions (Ubuntu, Linux Mint, Pop!_OS, Debian)." \
        "Detected System: ID='${ID:-unknown}', ID_LIKE='${ID_LIKE:-}'"
    exit 1
fi

FREE_SPACE_MB=$(df_mb 4 "${SCRIPT_DIR}")
if [ "${FREE_SPACE_MB}" -lt 2048 ]; then
    warn "Low disk space detected: $(( FREE_SPACE_MB / 1024 )) GB available (2 GB recommended)."
    confirm "Continue anyway?" || { info "Installation cancelled."; exit 0; }
fi

# ==============================================================================
# Version Selection & Patch Pre-Validation
# ==============================================================================
printf '%s\n%s\n%s\n' \
    "${BLUE}${EQ}${RESET}" \
    "${BOLD}  Select Kernel Source Version for AMDGPU DKMS Module${RESET}" \
    "${BLUE}${EQ}${RESET}"
echo "  ${BOLD}1)${RESET} Kernel 7.3.0         ${GREEN}(Stable - Oct 2026)${RESET}"
echo "  ${BOLD}2)${RESET} Kernel 7.3.x         ${CYAN}(Auto-detect latest 7.3 point release)${RESET}"
echo "  ${BOLD}3)${RESET} Quit"
echo "${BLUE}${DA}${RESET}"
read -r -p "  Enter your choice [1-3]: " choice

case "${choice}" in
    1) KERNEL_VERSION="7.3" ;;
    2)
        info "Checking cdn.kernel.org for the latest 7.3.x release..."
        LATEST=$(fetch_url "https://cdn.kernel.org/pub/linux/kernel/v7.x/" \
            | grep -o 'linux-7\.3\.[0-9]*\.tar\.xz' | sort -V | tail -n 1 || true)
        if [ -z "${LATEST}" ]; then
            error "Could not find any 7.3.x point releases on cdn.kernel.org."
            info "If 7.3.1 has not been released yet, re-run and choose Option 1 (Kernel 7.3.0)."
            exit 1
        fi
        KERNEL_VERSION="${LATEST#linux-}"
        KERNEL_VERSION="${KERNEL_VERSION%.tar.xz}"
        success "Found latest release: ${BOLD}Linux ${KERNEL_VERSION}${RESET}"
        ;;
    3) info "Exiting installer. No changes were made."; exit 0 ;;
    *) error "Invalid selection '${choice}'. Exiting."; exit 1 ;;
esac

SOURCE_MAJOR_MINOR="7.3"
PATCH_VERSION="7.3.0"
KERNEL_TARBALL="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/${KERNEL_TARBALL}"
PATCH_FILE="${SCRIPT_DIR}/iMac5K-${PATCH_VERSION}.patch"
SOURCE_DIR="${SCRIPT_DIR}/linux-${KERNEL_VERSION}"
DKMS_VERSION="${KERNEL_VERSION}"
DKMS_SRC_DIR="/usr/src/${DKMS_NAME}-${DKMS_VERSION}"

if [ "${RUNNING_MAJOR_MINOR}" != "${SOURCE_MAJOR_MINOR}" ]; then
    echo ""
    warn "Version mismatch: running ${BOLD}${RUNNING_KERNEL}${RESET} (${RUNNING_MAJOR_MINOR}) vs source ${BOLD}${KERNEL_VERSION}${RESET} (${SOURCE_MAJOR_MINOR})."
    warn "Building amdgpu against a different kernel series often fails due to DRM API changes."
    confirm "Continue anyway?" || { info "Installation cancelled."; exit 0; }
fi

if [ ! -f "${PATCH_FILE}" ]; then
    error "Required patch file not found: ${BOLD}${PATCH_FILE}${RESET}"
    info "Make sure 'iMac5K-${PATCH_VERSION}.patch' is in the same folder as this script."
    exit 1
fi
success "Verified patch file: $(basename "${PATCH_FILE}")"

PATCH_PATHS=$(awk '/^--- /{m=$2;s=1;next} s&&/^\+\+\+ /{p=($2=="/dev/null"?m:$2);sub(/^[^\/]+\//,"",p);if(p&&p!="/dev/null")print p} {s=0}' "${PATCH_FILE}" | sort -u || true)
if ! grep -q '^drivers/gpu/drm/amd/' <<< "${PATCH_PATHS}"; then
    error "No changes to 'drivers/gpu/drm/amd/' found in $(basename "${PATCH_FILE}"). Exiting."
    exit 1
fi

NON_AMD_FILES=$(grep -v '^drivers/gpu/drm/amd/' <<< "${PATCH_PATHS}" | grep -v '^$' || true)
if [ -n "${NON_AMD_FILES}" ]; then
    echo ""
    warn "Patch also touches files outside 'drivers/gpu/drm/amd/' (these will be skipped):"
    while IFS= read -r f; do info "  - ${f}"; done <<< "${NON_AMD_FILES}"
fi

if [ -d "${SOURCE_DIR}" ]; then
    echo ""
    warn "Existing build folder '${BOLD}linux-${KERNEL_VERSION}${RESET}' found in ${SCRIPT_DIR}."
    if confirm "Delete it and start a clean build?"; then
        rm -rf "${SOURCE_DIR}"
        success "Old build directory removed."
    else
        info "Build cancelled to avoid overwriting existing files."
        exit 0
    fi
fi

# ==============================================================================
# Step 1: Administrative Privileges & Tracking
# ==============================================================================
print_step "Requesting Administrative Privileges (sudo)"
info "Your password is required to install DKMS tools and register the module."
sudo -v
success "Administrative privileges granted."

while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
SUDO_PID=$!

START_TIME=$SECONDS
START_USED_MB=$(df_mb 3 "${SCRIPT_DIR}")

# ==============================================================================
# Step 2: Install Build & DKMS Dependencies
# ==============================================================================
print_step "Installing Required Build & DKMS Tools"
APT_PACKAGES=(dkms build-essential wget patch patchutils gawk xz-utils zstd)
if [ ! -d "/lib/modules/${RUNNING_KERNEL}/build" ]; then
    APT_PACKAGES+=("linux-headers-${RUNNING_KERNEL}")
else
    info "Kernel headers for ${BOLD}${RUNNING_KERNEL}${RESET} are already present."
fi

sudo apt-get update -qq
sudo apt-get install -y "${APT_PACKAGES[@]}"
[ -d "/lib/modules/${RUNNING_KERNEL}/build" ] || { error "Kernel headers missing at /lib/modules/${RUNNING_KERNEL}/build."; exit 1; }
success "All required DKMS and build packages are installed."

# ==============================================================================
# Step 3: Download & Extract Only AMDGPU Source
# ==============================================================================
print_step "Fetching and Extracting AMDGPU Driver Source"
if [ -f "${SCRIPT_DIR}/${KERNEL_TARBALL}" ]; then
    success "Found existing archive '${KERNEL_TARBALL}'. Skipping download."
else
    info "Downloading ${KERNEL_TARBALL} from kernel.org..."
    wget -c --show-progress -O "${SCRIPT_DIR}/${KERNEL_TARBALL}.part" "${KERNEL_URL}"
    mv "${SCRIPT_DIR}/${KERNEL_TARBALL}.part" "${SCRIPT_DIR}/${KERNEL_TARBALL}"
    success "Download complete."
fi

info "Extracting only 'drivers/gpu/drm/amd' from ${KERNEL_TARBALL}..."
tar -xf "${SCRIPT_DIR}/${KERNEL_TARBALL}" -C "${SCRIPT_DIR}" "linux-${KERNEL_VERSION}/drivers/gpu/drm/amd"
[ -d "${SOURCE_DIR}/drivers/gpu/drm/amd" ] || { error "Failed to extract AMDGPU source from ${KERNEL_TARBALL}."; exit 1; }
success "AMDGPU source extracted to 'linux-${KERNEL_VERSION}/drivers/gpu/drm/amd'."

# ==============================================================================
# Step 4: Filter & Apply 5K iMac AMDGPU Patch
# ==============================================================================
print_step "Applying 5K iMac AMDGPU Patch"
cd "${SOURCE_DIR}"
FILTERED_PATCH="${SOURCE_DIR}/amdgpu-only.patch"

filterdiff -p1 -i 'drivers/gpu/drm/amd/*' "${PATCH_FILE}" > "${FILTERED_PATCH}"
[ -s "${FILTERED_PATCH}" ] || { error "Filtered patch is empty—no applicable AMDGPU hunks found."; exit 1; }

if ! patch -p1 --dry-run -s < "${FILTERED_PATCH}" 2>/dev/null; then
    printf '\n%s\n%s  🚨 PATCH FAILED: Code Conflicts Detected%s\n%s\n' "${RED}${EQ}${RESET}" "${RED}${BOLD}" "${RESET}" "${RED}${EQ}${RESET}"
    echo "  The AMDGPU source conflicts with ${BOLD}$(basename "${PATCH_FILE}")${RESET}:"
    echo "${DIM}${DA}${RESET}"
    patch -p1 < "${FILTERED_PATCH}" || true
    echo "${DIM}${DA}${RESET}"
    echo "  ${GREEN}Your system has not been modified.${RESET} Check '${BOLD}*.rej${RESET}' files in"
    echo "  '${BOLD}linux-${KERNEL_VERSION}/drivers/gpu/drm/amd${RESET}' and '${BOLD}${FILTERED_PATCH}${RESET}'."
    echo "${RED}${EQ}${RESET}"
    exit 1
fi

patch -p1 < "${FILTERED_PATCH}"
success "5K iMac AMDGPU patch applied cleanly!"

# ==============================================================================
# Step 5: Prepare AMDGPU DKMS Source Tree
# ==============================================================================
print_step "Preparing AMDGPU DKMS Source Tree"
while IFS= read -r old_ver; do
    [ -n "${old_ver}" ] || continue
    info "Removing existing DKMS registration: ${BOLD}${DKMS_NAME}/${old_ver}${RESET}..."
    sudo dkms remove "${DKMS_NAME}/${old_ver}" --all || true
    sudo rm -rf "/usr/src/${DKMS_NAME}-${old_ver}"
done < <(dkms status "${DKMS_NAME}" 2>/dev/null | awk -F'[,/: ]+' '{print $2}' | sort -u)

sudo rm -rf "${DKMS_SRC_DIR}"
sudo mkdir -p "${DKMS_SRC_DIR}"
sudo cp -a "${SOURCE_DIR}/drivers/gpu/drm/amd/." "${DKMS_SRC_DIR}/"

echo 'obj-m := amdgpu/' | sudo tee "${DKMS_SRC_DIR}/Makefile" >/dev/null

info "Adapting Makefiles and trace headers for out-of-tree DKMS compilation..."
sudo find "${DKMS_SRC_DIR}" -name 'Makefile' -exec \
    sed -i -e 's|\$(srctree)/\$(src)|$(src)|g' -e 's|\$(srctree)/drivers/gpu/drm/amd|$(M)|g' {} +
sudo find "${DKMS_SRC_DIR}" -name '*trace*.h' -exec \
    sed -i 's|^\(#define[[:space:]]\+TRACE_INCLUDE_PATH[[:space:]]\+\)\.\./\.\./drivers/gpu/drm/amd/.*|\1.|' {} +

sudo tee "${DKMS_SRC_DIR}/dkms.conf" >/dev/null <<EOF
PACKAGE_NAME="${DKMS_NAME}"
PACKAGE_VERSION="${DKMS_VERSION}"
AUTOINSTALL="yes"
REMAKE_INITRD="yes"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build CONFIG_DRM_AMDGPU=m -j\$(nproc) modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build clean"
BUILT_MODULE_NAME[0]="amdgpu"
BUILT_MODULE_LOCATION[0]="amdgpu"
DEST_MODULE_LOCATION[0]="/updates/dkms"
EOF
success "DKMS source tree prepared at ${DKMS_SRC_DIR}."

# ==============================================================================
# Step 6: Build & Install AMDGPU DKMS Module
# ==============================================================================
print_step "Building & Installing AMDGPU DKMS Module ($(nproc) CPU Threads)"
info "Registering, compiling, and installing ${BOLD}${DKMS_NAME}/${DKMS_VERSION}${RESET} for ${BOLD}${RUNNING_KERNEL}${RESET}..."
sudo dkms add -m "${DKMS_NAME}" -v "${DKMS_VERSION}"
sudo dkms build -m "${DKMS_NAME}" -v "${DKMS_VERSION}" -k "${RUNNING_KERNEL}"
sudo dkms install -m "${DKMS_NAME}" -v "${DKMS_VERSION}" -k "${RUNNING_KERNEL}" --force
success "AMDGPU DKMS module built and installed!"

# ==============================================================================
# Summary
# ==============================================================================
ELAPSED=$(( SECONDS - START_TIME ))
END_USED_MB=$(df_mb 3 "${SCRIPT_DIR}")
SPACE_USED_MB=$(( END_USED_MB > START_USED_MB ? END_USED_MB - START_USED_MB : 0 ))

printf '\n%s\n%s  🎉 AMDGPU DKMS BUILD AND INSTALLATION COMPLETE!%s\n%s\n' \
    "${GREEN}${EQ}${RESET}" "${GREEN}${BOLD}" "${RESET}" "${GREEN}${EQ}${RESET}"
printf "  ${BOLD}Total Time Taken:${RESET}        %02dh %02dm %02ds\n" $((ELAPSED/3600)) $((ELAPSED%3600/60)) $((ELAPSED%60))
echo "  ${BOLD}Local Space Used:${RESET}        ~${SPACE_USED_MB} MB"
echo "  ${BOLD}DKMS Module:${RESET}             ${CYAN}${DKMS_NAME}/${DKMS_VERSION}${RESET}"
echo "  ${BOLD}Target Kernel:${RESET}           ${CYAN}${RUNNING_KERNEL}${RESET}"
echo "${GREEN}${DA}${RESET}"
echo "  ${BOLD}Next Steps:${RESET}"
echo "  1. Restart your iMac to load the patched ${BOLD}amdgpu${RESET} driver."
echo "  2. Verify after reboot: ${DIM}modinfo amdgpu | grep filename${RESET} (should show ${BOLD}updates/dkms/amdgpu.ko*${RESET})."
echo "  3. You can safely delete '${BOLD}linux-${KERNEL_VERSION}${RESET}' in this folder (DKMS keeps a copy in ${BOLD}${DKMS_SRC_DIR}${RESET})."
echo "  4. To revert to stock: ${DIM}sudo dkms remove ${DKMS_NAME}/${DKMS_VERSION} --all && sudo update-initramfs -u${RESET}"
echo "${GREEN}${EQ}${RESET}"
