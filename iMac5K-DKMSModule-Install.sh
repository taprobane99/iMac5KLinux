#!/bin/bash
set -eEuo pipefail

DKMS_NAME="amdgpu-imac5k"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
SUDO_PID=""

info()    { echo "[*] $*"; }
warn()    { echo "[!] $*"; }
die()     { echo "[ERROR] $*" >&2; exit 1; }
confirm() { local a; read -r -p "$1 [y/N]: " a; [[ "$a" =~ ^[Yy]$ ]]; }

trap '[ -n "$SUDO_PID" ] && kill "$SUDO_PID" 2>/dev/null || true' EXIT
trap 'die "Stopped unexpectedly at line $LINENO (exit $?)"' ERR

# --- Pre-flight checks ---
(( EUID != 0 )) || die "Do not run with sudo or as root."
[ -f /etc/os-release ] && . /etc/os-release || die "Cannot identify OS."
[[ "${ID:-}" =~ ^(debian|ubuntu|linuxmint)$ || "${ID_LIKE:-}" =~ (debian|ubuntu) ]] \
    || die "Unsupported distro (${ID:-unknown}). Debian/Ubuntu-based only."

echo "Select target kernel series:"
echo "  1) Kernel 7.3 (uses iMac5K-7.3.0.patch)"
echo "  2) Kernel 7.4 (uses iMac5K-7.4.0.patch; stages automatically if 7.4 isn't installed yet)"
read -r -p "Choice [1-2]: " CHOICE

case "$CHOICE" in
    1) KERNEL_VERSION="7.3"; PATCH_VERSION="7.3.0" ;;
    2) KERNEL_VERSION="7.4"; PATCH_VERSION="7.4.0" ;;
    *) die "Invalid choice." ;;
esac

KERNEL_REGEX="^${KERNEL_VERSION//./\\.}\\."
KERNEL_TARBALL="linux-${KERNEL_VERSION}.tar.xz"
KERNEL_URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/${KERNEL_TARBALL}"
PATCH_FILE="${SCRIPT_DIR}/iMac5K-${PATCH_VERSION}.patch"
SOURCE_DIR="${SCRIPT_DIR}/linux-${KERNEL_VERSION}"
DKMS_SRC_DIR="/usr/src/${DKMS_NAME}-${KERNEL_VERSION}"

[ -f "$PATCH_FILE" ] || die "Missing patch file: $PATCH_FILE"

# Detect installed kernels matching the chosen series
TARGET_KERNELS=()
for d in /lib/modules/"${KERNEL_VERSION}".*; do
    [ -d "$d" ] && TARGET_KERNELS+=("$(basename "$d")")
done
if (( ${#TARGET_KERNELS[@]} == 0 )) && [ "$KERNEL_VERSION" = "7.3" ]; then
    TARGET_KERNELS=("$(uname -r)")
fi

if (( ${#TARGET_KERNELS[@]} == 0 )); then
    info "No Kernel ${KERNEL_VERSION}.* installed — will stage ${DKMS_NAME}/${KERNEL_VERSION} in DKMS."
else
    info "Will build and install ${DKMS_NAME}/${KERNEL_VERSION} for: ${TARGET_KERNELS[*]}"
fi

confirm "Proceed?" || exit 0

if [ -d "$SOURCE_DIR" ]; then
    confirm "Remove existing '$SOURCE_DIR' for a clean build?" || exit 0
    rm -rf "$SOURCE_DIR"
fi

# --- Sudo & dependencies ---
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &
SUDO_PID=$!

APT_PKGS=(dkms build-essential wget patch patchutils xz-utils zstd)
for kver in "${TARGET_KERNELS[@]}"; do
    [ -d "/lib/modules/${kver}/build" ] || APT_PKGS+=("linux-headers-${kver}")
done

info "Installing dependencies..."
sudo apt-get update -qq
sudo apt-get install -y "${APT_PKGS[@]}"

for kver in "${TARGET_KERNELS[@]}"; do
    [ -d "/lib/modules/${kver}/build" ] || die "Missing kernel headers for $kver."
done

# --- Fetch, extract, and patch AMDGPU source ---
if [ ! -f "${SCRIPT_DIR}/${KERNEL_TARBALL}" ]; then
    info "Downloading ${KERNEL_TARBALL}..."
    wget -c --show-progress -O "${SCRIPT_DIR}/${KERNEL_TARBALL}.part" "$KERNEL_URL"
    mv "${SCRIPT_DIR}/${KERNEL_TARBALL}.part" "${SCRIPT_DIR}/${KERNEL_TARBALL}"
fi

info "Extracting drivers/gpu/drm/amd..."
tar -xf "${SCRIPT_DIR}/${KERNEL_TARBALL}" -C "$SCRIPT_DIR" "linux-${KERNEL_VERSION}/drivers/gpu/drm/amd"

info "Applying $(basename "$PATCH_FILE")..."
cd "$SOURCE_DIR"
FILTERED_PATCH="${SOURCE_DIR}/amdgpu-only.patch"
filterdiff -p1 -i 'drivers/gpu/drm/amd/*' "$PATCH_FILE" > "$FILTERED_PATCH"
[ -s "$FILTERED_PATCH" ] || die "No drivers/gpu/drm/amd/ hunks found in $(basename "$PATCH_FILE")."

patch -p1 --dry-run -s < "$FILTERED_PATCH" || { patch -p1 < "$FILTERED_PATCH" || true; die "Patch conflict detected."; }
patch -p1 < "$FILTERED_PATCH"

# --- Prepare DKMS tree ---
# Pin existing 7.3 module so it won't fail when Kernel 7.4 is installed
if [ "$KERNEL_VERSION" = "7.4" ] && [ -f "/usr/src/${DKMS_NAME}-7.3/dkms.conf" ]; then
    if ! grep -q '^BUILD_EXCLUSIVE_KERNEL=' "/usr/src/${DKMS_NAME}-7.3/dkms.conf"; then
        info "Pinning existing ${DKMS_NAME}/7.3 to Kernel 7.3.*..."
        echo 'BUILD_EXCLUSIVE_KERNEL="^7\.3\."' | sudo tee -a "/usr/src/${DKMS_NAME}-7.3/dkms.conf" >/dev/null
    fi
fi

# Replace only the same version if already registered
if dkms status "${DKMS_NAME}/${KERNEL_VERSION}" 2>/dev/null | grep -q "$DKMS_NAME"; then
    info "Removing previous ${DKMS_NAME}/${KERNEL_VERSION} registration..."
    sudo dkms remove "${DKMS_NAME}/${KERNEL_VERSION}" --all || true
fi

sudo rm -rf "$DKMS_SRC_DIR" "/var/lib/dkms/${DKMS_NAME}/${KERNEL_VERSION}"
sudo mkdir -p "$DKMS_SRC_DIR"
sudo cp -a "${SOURCE_DIR}/drivers/gpu/drm/amd/." "${DKMS_SRC_DIR}/"
echo 'obj-m := amdgpu/' | sudo tee "${DKMS_SRC_DIR}/Makefile" >/dev/null

sudo find "$DKMS_SRC_DIR" -name 'Makefile' -exec \
    sed -i -e 's|\$(srctree)/\$(src)|$(src)|g' -e 's|\$(srctree)/drivers/gpu/drm/amd|$(M)|g' {} +
sudo find "$DKMS_SRC_DIR" -name '*trace*.h' -exec \
    sed -i 's|^\(#define[[:space:]]\+TRACE_INCLUDE_PATH[[:space:]]\+\)\.\./\.\./drivers/gpu/drm/amd/.*|\1.|' {} +

sudo tee "${DKMS_SRC_DIR}/dkms.conf" >/dev/null <<EOF
PACKAGE_NAME="${DKMS_NAME}"
PACKAGE_VERSION="${KERNEL_VERSION}"
BUILD_EXCLUSIVE_KERNEL="${KERNEL_REGEX}"
AUTOINSTALL="yes"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build CONFIG_DRM_AMDGPU=m -j\$(nproc) modules"
CLEAN="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build clean"
BUILT_MODULE_NAME[0]="amdgpu"
BUILT_MODULE_LOCATION[0]="amdgpu"
DEST_MODULE_LOCATION[0]="/updates/dkms"
EOF

# --- Register & build ---
info "Registering ${DKMS_NAME}/${KERNEL_VERSION} with DKMS..."
sudo dkms add -m "$DKMS_NAME" -v "$KERNEL_VERSION"

if (( ${#TARGET_KERNELS[@]} == 0 )); then
    info "Done! ${DKMS_NAME}/${KERNEL_VERSION} is staged and will build automatically when Kernel ${KERNEL_VERSION} is installed."
else
    for kver in "${TARGET_KERNELS[@]}"; do
        info "Building and installing for ${kver}..."
        sudo dkms build -m "$DKMS_NAME" -v "$KERNEL_VERSION" -k "$kver"
        sudo dkms install -m "$DKMS_NAME" -v "$KERNEL_VERSION" -k "$kver" --force
        sudo update-initramfs -u -k "$kver"
    done
    info "Done! Reboot into Kernel ${KERNEL_VERSION} and verify with: modinfo amdgpu | grep filename"
fi

if confirm "Delete temporary 'linux-${KERNEL_VERSION}' folder and '${KERNEL_TARBALL}'?"; then
    cd "$SCRIPT_DIR"
    rm -rf "$SOURCE_DIR" "${SCRIPT_DIR}/${KERNEL_TARBALL}"
fi
