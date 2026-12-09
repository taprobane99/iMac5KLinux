#!/bin/sh
# build-cs420x-imac171-dkms.sh
# Installs a DKMS package for iMac17,1 (0x106b:0x8200) CS4206 audio that
# fetches matching kernel source + private HDA headers and applies cs420x.patch
# automatically on every kernel upgrade.

set -eu

PKG_NAME="snd-hda-codec-cs420x-imac171"
PKG_VER="1.0"
KSRC_VER=""
TARGET_KVER=$(uname -r)
DKMS_SRC="/usr/src/${PKG_NAME}-${PKG_VER}"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
PATCH_FILE="${SCRIPT_DIR}/cs420x-complete.patch"
TARBALL=""
UNINSTALL=0

usage() {
    cat <<'EOF'
Usage: sudo ./build-cs420x-imac171-dkms.sh [OPTIONS]

Options:
  --ksrc VER        Override upstream source version (default: auto-detected)
  --kver KVER       Target installed kernel version (default: uname -r)
  --tarball PATH    Use an existing linux-X.Y*.tar.xz instead of downloading
  --patch PATH      Path to external patch file (default: ./cs420x-complete.patch)
  --uninstall       Remove the DKMS module and source tree cleanly
  -h, --help        Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --ksrc)      shift; KSRC_VER="${1:-}" ;;
        --kver)      shift; TARGET_KVER="${1:-}" ;;
        --tarball)   shift; TARBALL="${1:-}" ;;
        --patch)     shift; PATCH_FILE="${1:-}" ;;
        --uninstall) UNINSTALL=1 ;;
        -h|--help)   usage; exit 0 ;;
        *)           printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

[ "$(id -u)" -eq 0 ] || { printf 'Run this script with sudo.\n' >&2; exit 1; }

if [ "$UNINSTALL" -eq 1 ]; then
    printf 'Removing DKMS package %s/%s...\n' "$PKG_NAME" "$PKG_VER"
    dkms remove -m "$PKG_NAME" -v "$PKG_VER" --all 2>/dev/null || true
    rm -rf "$DKMS_SRC"
    depmod -a "$TARGET_KVER"
    printf 'Removed. Stock module path: %s\n' "$(modinfo -k "$TARGET_KVER" -n snd-hda-codec-cs420x 2>/dev/null || echo unknown)"
    exit 0
fi

[ -f "$PATCH_FILE" ] || { printf 'Patch file not found: %s\n' "$PATCH_FILE" >&2; exit 1; }
[ -z "$TARBALL" ] || [ -f "$TARBALL" ] || { printf 'Tarball not found: %s\n' "$TARBALL" >&2; exit 1; }
[ -z "$TARBALL" ] || TARBALL=$(readlink -f "$TARBALL")

# 1. Install build prerequisites if missing
MISSING_PKGS=""
command -v dkms >/dev/null 2>&1  || MISSING_PKGS="$MISSING_PKGS dkms"
command -v make >/dev/null 2>&1  || MISSING_PKGS="$MISSING_PKGS build-essential"
command -v curl >/dev/null 2>&1  || MISSING_PKGS="$MISSING_PKGS curl"
command -v xz >/dev/null 2>&1    || MISSING_PKGS="$MISSING_PKGS xz-utils"
command -v patch >/dev/null 2>&1 || MISSING_PKGS="$MISSING_PKGS patch"
[ -d "/lib/modules/${TARGET_KVER}/build" ] || MISSING_PKGS="$MISSING_PKGS linux-headers-${TARGET_KVER}"

if [ -n "$MISSING_PKGS" ]; then
    printf 'Installing missing packages:%s\n' "$MISSING_PKGS"
    apt-get update
    # shellcheck disable=SC2086
    apt-get install -y $MISSING_PKGS
fi

# 2. Reset any previous DKMS installation and copy patch
dkms remove -m "$PKG_NAME" -v "$PKG_VER" --all 2>/dev/null || true
rm -rf "$DKMS_SRC"
mkdir -p "$DKMS_SRC"
cp "$PATCH_FILE" "${DKMS_SRC}/cs420x.patch"

# 3. Generate DKMS PRE_BUILD hook (runs automatically on every kernel upgrade)
cat <<'EOF' > "${DKMS_SRC}/prepare.sh"
#!/bin/sh
set -eu

KVER="$1"
KDIR="$2"
CACHE_DIR="/var/cache/cs420x-imac171"

mm() { printf '%s' "${1%%-*}" | cut -d. -f1,2; }

KVER_MM=$(mm "$KVER")
KSRC_VER="${CS420X_KSRC_VER:-$(make -s --no-print-directory -C "$KDIR" kernelversion 2>/dev/null || true)}"
[ -n "$KSRC_VER" ] || KSRC_VER="${KVER%%-*}"
KSRC_VER="${KSRC_VER%.0}"

[ "$(mm "$KSRC_VER")" = "$KVER_MM" ] || {
    printf 'ERROR: Source %s does not match kernel %s (ABI mismatch).\n' "$KSRC_VER" "$KVER" >&2
    exit 1
}

TARBALL="${CS420X_TARBALL:-}"
if [ -z "$TARBALL" ]; then
    mkdir -p "$CACHE_DIR"
    VERS="$KSRC_VER"
    [ "$KSRC_VER" = "$KVER_MM" ] || VERS="$KSRC_VER $KVER_MM"
    for v in $VERS; do
        TARBALL="${CACHE_DIR}/linux-${v}.tar.xz"
        [ -f "$TARBALL" ] && break
        URL="https://cdn.kernel.org/pub/linux/kernel/v${v%%.*}.x/linux-${v}.tar.xz"
        printf 'Downloading %s...\n' "$URL"
        if curl -fL -o "${TARBALL}.part" "$URL"; then
            mv "${TARBALL}.part" "$TARBALL"
            break
        fi
        rm -f "${TARBALL}.part"
        TARBALL=""
    done
    [ -n "$TARBALL" ] || { printf 'ERROR: Failed to fetch kernel source for %s.\n' "$KVER" >&2; exit 1; }
fi

TOP_DIR=$(tar -tJf "$TARBALL" 2>/dev/null | head -n 1 | cut -d/ -f1)
[ "$(mm "${TOP_DIR#linux-}")" = "$KVER_MM" ] || {
    printf 'ERROR: Tarball %s (%s) does not match kernel %s.\n' "$TARBALL" "${TOP_DIR:-bad}" "$KVER" >&2
    exit 1
}

rm -rf sound
tar --wildcards -xJf "$TARBALL" --strip-components=1 \
    "${TOP_DIR}/sound/hda/codecs/cirrus/cs420x.c" \
    "${TOP_DIR}/sound/hda/common/*.h" \
    "${TOP_DIR}/sound/hda/codecs/*.h"

patch -p1 -N -l < cs420x.patch
EOF
chmod +x "${DKMS_SRC}/prepare.sh"

# 4. Generate out-of-tree Kbuild Makefile and dkms.conf
printf 'KDIR ?= /lib/modules/$(shell uname -r)/build\n\nobj-m := snd-hda-codec-cs420x.o\nsnd-hda-codec-cs420x-y := sound/hda/codecs/cirrus/cs420x.o\n\nccflags-y += -I$(src)/sound/hda/common -I$(src)/sound/hda/codecs -I$(src)/sound/hda/codecs/cirrus\n\nall:\n\t$(MAKE) -C $(KDIR) M=$(CURDIR) modules\n\nclean:\n\t$(MAKE) -C $(KDIR) M=$(CURDIR) clean\n' \
    > "${DKMS_SRC}/Makefile"

cat <<EOF > "${DKMS_SRC}/dkms.conf"
PACKAGE_NAME="${PKG_NAME}"
PACKAGE_VERSION="${PKG_VER}"
BUILT_MODULE_NAME[0]="snd-hda-codec-cs420x"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
PRE_BUILD="prepare.sh \${kernelver} \${kernel_source_dir}"
MAKE[0]="make KDIR=\${kernel_source_dir} all"
CLEAN="make KDIR=\${kernel_source_dir} clean"
EOF

# 5. Build and install via DKMS
printf 'Building and installing DKMS module for kernel %s...\n' "$TARGET_KVER"
dkms add -m "$PKG_NAME" -v "$PKG_VER"
CS420X_KSRC_VER="$KSRC_VER" CS420X_TARBALL="$TARBALL" \
    dkms build -m "$PKG_NAME" -v "$PKG_VER" -k "$TARGET_KVER"
dkms install -m "$PKG_NAME" -v "$PKG_VER" -k "$TARGET_KVER" --force
depmod -a "$TARGET_KVER"

# 6. Post-install verification & modprobe override check
printf '\n=== Installed Module ===\n'
dkms status "$PKG_NAME"
modinfo -k "$TARGET_KVER" -n snd-hda-codec-cs420x

if grep -rnE "model=imac27|imac171-hda\.fw" /etc/modprobe.d/ 2>/dev/null; then
    printf '\nWARNING: Remove or comment out the model=imac27 / patch= line(s) above so\n'
    printf 'SND_PCI_QUIRK(0x106b, 0x8200) auto-selects CS420X_IMAC171 on load.\n'
fi

printf '\nDone. Reboot (or stop PipeWire and reload snd_hda_codec_cs420x) to activate.\n'

# Hot-reload the patched snd_hda_codec_cs420x module without rebooting
reload_cs420x() {
    local hda_pci="" card_num="" dev
    for dev in /sys/bus/hdaudio/devices/hdaudioC*D*; do
        [ -e "$dev" ] || continue
        if grep -qi '^0x10134206$' "$dev/vendor_id" 2>/dev/null || \
           [ "$(basename "$(readlink -f "$dev/driver" 2>/dev/null)")" = "snd_hda_codec_cs420x" ]; then
            hda_pci=$(basename "$(readlink -f "$dev/..")")
            card_num=$(basename "$dev" | sed -E 's/^hdaudioC([0-9]+)D.*/\1/')
            break
        fi
    done

    if [ -z "$hda_pci" ]; then
        echo "Warning: Could not find CS4206 HDA PCI controller; reboot to load the new module."
        return 1
    fi

    run_user_ctl() {
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            local uid
            uid=$(id -u "$SUDO_USER")
            sudo -u "$SUDO_USER" \
                XDG_RUNTIME_DIR="/run/user/$uid" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
                systemctl --user "$@"
        else
            systemctl --user "$@"
        fi
    }

    echo "Stopping PipeWire/WirePlumber to release $hda_pci (card $card_num)..."
    run_user_ctl stop wireplumber pipewire-pulse.socket pipewire-pulse pipewire.socket pipewire 2>/dev/null || true
    sleep 0.5

    if [ -n "$card_num" ] && command -v fuser >/dev/null 2>&1 && \
       sudo fuser "/dev/snd/controlC${card_num}" "/dev/snd/pcmC${card_num}"* "/dev/snd/hwC${card_num}"* 2>/dev/null | grep -q '[0-9]'; then
        echo "Warning: Another process is still using ALSA card $card_num; skipping live reload (reboot instead)."
        run_user_ctl start pipewire.socket pipewire-pulse.socket pipewire pipewire-pulse wireplumber 2>/dev/null || true
        return 1
    fi

    echo "Unbinding $hda_pci and reloading snd_hda_codec_cs420x..."
    if [ -e "/sys/bus/pci/drivers/snd_hda_intel/$hda_pci" ]; then
        echo "$hda_pci" | sudo tee /sys/bus/pci/drivers/snd_hda_intel/unbind >/dev/null
    fi

    if sudo modprobe -r snd_hda_codec_cs420x; then
        sudo modprobe snd_hda_codec_cs420x
    else
        echo "Warning: Could not unload snd_hda_codec_cs420x (still in use); rebinding $hda_pci."
    fi

    if [ ! -e "/sys/bus/pci/drivers/snd_hda_intel/$hda_pci" ]; then
        echo "$hda_pci" | sudo tee /sys/bus/pci/drivers/snd_hda_intel/bind >/dev/null
    fi
    sleep 0.5

    echo "Restarting PipeWire/WirePlumber..."
    run_user_ctl start pipewire.socket pipewire-pulse.socket pipewire pipewire-pulse wireplumber
}

reload_cs420x
