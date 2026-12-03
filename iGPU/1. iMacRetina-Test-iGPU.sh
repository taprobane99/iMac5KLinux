#!/bin/sh
set -eu

# Installs imac-headless.vbt from this script's directory, adds i915 and
# acpi_backlight boot params idempotently to GRUB, downloads/installs
# apple_set_os.efi, adds a safe manual GRUB menu entry, and enables
# ppa:ernstp/mesarc if the installed Mesa version is below 26.3.

VBT_NAME="imac-headless.vbt"
VBT_DEST="/usr/lib/firmware/i915/$VBT_NAME"
VBT_PARAM="i915.vbt_firmware=i915/$VBT_NAME"
DISPLAY_PARAM="i915.disable_display=1"
BACKLIGHT_PARAM="acpi_backlight=video"

MESA_MIN="26.3~"
MESA_PPA="ppa:ernstp/mesarc"

EFI_URL="https://github.com/0xbb/apple_set_os.efi/releases/download/v1/apple_set_os.efi"
EFI_MOUNT="/boot/efi"
EFI_DIR="$EFI_MOUNT/EFI/custom"
EFI_DEST="$EFI_DIR/apple_set_os.efi"

GRUB_DEFAULT="/etc/default/grub"
GRUB_BACKUP="/etc/default/grub.bak.imac-igpu"
GRUB_CUSTOM="/etc/grub.d/40_custom"
GRUB_MARKER="BEGIN imac-headless-igpu"

TMP_EFI=""
TMP_GRUB=""

cleanup() {
    rm -f "$TMP_EFI" "$TMP_GRUB"
}
trap cleanup EXIT HUP INT TERM

die() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

[ "$(id -u)" -eq 0 ] || die "Run this script with sudo or as root."

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
VBT_SRC="$SCRIPT_DIR/$VBT_NAME"

# 1. Validate and install imac-headless.vbt
[ -f "$VBT_SRC" ] || die "Cannot find $VBT_SRC in the same folder as this script."
VBT_MAGIC=$(dd if="$VBT_SRC" bs=4 count=1 2>/dev/null)
[ "$VBT_MAGIC" = '$VBT' ] || die "$VBT_SRC does not start with a valid \$VBT header."

mkdir -p /usr/lib/firmware/i915
cp "$VBT_SRC" "$VBT_DEST"
chmod 0644 "$VBT_DEST"
printf '[1/6] Installed %s -> %s\n' "$VBT_SRC" "$VBT_DEST"

# 2. Pack VBT into initramfs (dracut default on Ubuntu 26.10, initramfs-tools fallback)
if dpkg -s dracut >/dev/null 2>&1 || [ -d /etc/dracut.conf.d ] && ! dpkg -s initramfs-tools >/dev/null 2>&1; then
    mkdir -p /etc/dracut.conf.d
    cat <<'EOF' > /etc/dracut.conf.d/imac-vbt.conf
install_items+=" /usr/lib/firmware/i915/imac-headless.vbt "
EOF
    chmod 0644 /etc/dracut.conf.d/imac-vbt.conf
    INITRD_MODE="dracut"
elif [ -d /etc/initramfs-tools/hooks ]; then
    cat <<'EOF' > /etc/initramfs-tools/hooks/imac-vbt
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in
    prereqs) prereqs; exit 0 ;;
esac

. /usr/share/initramfs-tools/hook-functions

copy_file firmware /usr/lib/firmware/i915/imac-headless.vbt /usr/lib/firmware/i915/imac-headless.vbt
EOF
    chmod 0755 /etc/initramfs-tools/hooks/imac-vbt
    INITRD_MODE="initramfs-tools"
else
    die "Neither dracut nor initramfs-tools configuration directory was found."
fi

printf '[2/6] Rebuilding initramfs via %s...\n' "$INITRD_MODE"
update-initramfs -u -k all

INITRD_CUR="/boot/initrd.img-$(uname -r)"
if [ -f "$INITRD_CUR" ]; then
    if command -v lsinitrd >/dev/null 2>&1; then
        lsinitrd "$INITRD_CUR" | grep -Fq "$VBT_NAME" || die "$VBT_NAME missing from $INITRD_CUR"
    elif command -v lsinitramfs >/dev/null 2>&1; then
        lsinitramfs "$INITRD_CUR" | grep -Fq "$VBT_NAME" || die "$VBT_NAME missing from $INITRD_CUR"
    fi
    printf '      Verified %s is packed inside %s\n' "$VBT_NAME" "$INITRD_CUR"
fi

# 3. Add i915 and backlight parameters to /etc/default/grub if missing, and ensure GRUB menu is visible
[ -f "$GRUB_DEFAULT" ] || die "$GRUB_DEFAULT not found."
if [ ! -f "$GRUB_BACKUP" ]; then
    cp -p "$GRUB_DEFAULT" "$GRUB_BACKUP"
    printf '      Saved backup of original GRUB defaults to %s\n' "$GRUB_BACKUP"
fi

add_grub_param() {
    param="$1"
    TMP_GRUB=$(mktemp /etc/default/grub.XXXXXX)
    awk -v param="$param" '
        BEGIN { found = 0 }
        /^[ \t]*GRUB_CMDLINE_LINUX_DEFAULT=/ {
            found = 1
            sub(/^[ \t]*GRUB_CMDLINE_LINUX_DEFAULT=/, "")
            quote = substr($0, 1, 1)
            if (quote == "\"" || quote == "\047") {
                val = substr($0, 2)
                sub(quote "[ \t]*(#.*)?$", "", val)
            } else {
                val = $0
                sub(/[ \t]*(#.*)?$/, "", val)
                quote = "\""
            }
            if (index(" " val " ", " " param " ") == 0) {
                val = (val == "" ? param : val " " param)
            }
            print "GRUB_CMDLINE_LINUX_DEFAULT=" quote val quote
            next
        }
        { print }
        END {
            if (!found) {
                print "GRUB_CMDLINE_LINUX_DEFAULT=\"" param "\""
            }
        }
    ' "$GRUB_DEFAULT" > "$TMP_GRUB"
    chmod 0644 "$TMP_GRUB"
    mv "$TMP_GRUB" "$GRUB_DEFAULT"
    TMP_GRUB=""
}

ensure_grub_menu_visible() {
    TMP_GRUB=$(mktemp /etc/default/grub.XXXXXX)
    awk '
        BEGIN { has_style = 0; has_timeout = 0 }
        /^[ \t]*GRUB_TIMEOUT_STYLE=/ {
            has_style = 1
            print "GRUB_TIMEOUT_STYLE=menu"
            next
        }
        /^[ \t]*GRUB_TIMEOUT=/ {
            has_timeout = 1
            val = $0
            sub(/^[ \t]*GRUB_TIMEOUT=/, "", val)
            gsub(/["\047 \t]/, "", val)
            if (val == "" || val == "0") {
                print "GRUB_TIMEOUT=5"
            } else {
                print $0
            }
            next
        }
        { print }
        END {
            if (!has_style)   print "GRUB_TIMEOUT_STYLE=menu"
            if (!has_timeout) print "GRUB_TIMEOUT=5"
        }
    ' "$GRUB_DEFAULT" > "$TMP_GRUB"
    chmod 0644 "$TMP_GRUB"
    mv "$TMP_GRUB" "$GRUB_DEFAULT"
    TMP_GRUB=""
}

add_grub_param "$DISPLAY_PARAM"
add_grub_param "$VBT_PARAM"
add_grub_param "$BACKLIGHT_PARAM"
ensure_grub_menu_visible
printf '[3/6] Updated %s with i915, acpi_backlight, and visible menu settings\n' "$GRUB_DEFAULT"

# 4. Download, verify, and install apple_set_os.efi onto the ESP
mountpoint -q "$EFI_MOUNT" || die "$EFI_MOUNT is not mounted."

TMP_EFI=$(mktemp /tmp/apple_set_os.XXXXXX.efi)
if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$TMP_EFI" "$EFI_URL"
elif command -v wget >/dev/null 2>&1; then
    wget -qO "$TMP_EFI" "$EFI_URL"
else
    die "Neither curl nor wget is installed."
fi

EFI_MAGIC=$(dd if="$TMP_EFI" bs=2 count=1 2>/dev/null)
[ "$EFI_MAGIC" = "MZ" ] || die "Downloaded apple_set_os.efi failed PE/MZ header check."
if command -v file >/dev/null 2>&1; then
    file "$TMP_EFI" | grep -q "PE32+.*EFI" || die "Downloaded file is not a 64-bit PE32+ EFI binary."
fi

mkdir -p "$EFI_DIR"
cp "$TMP_EFI" "$EFI_DEST"
printf '[4/6] Installed verified EFI binary to %s\n' "$EFI_DEST"

# 5. Add safe manual GRUB menu entry and regenerate grub.cfg
if [ ! -f "$GRUB_CUSTOM" ]; then
    cat <<'EOF' > "$GRUB_CUSTOM"
#!/bin/sh
exec tail -n +3 $0
# Custom GRUB menu entries
EOF
    chmod 0755 "$GRUB_CUSTOM"
fi

if ! grep -Fq "$GRUB_MARKER" "$GRUB_CUSTOM"; then
    cat <<'EOF' >> "$GRUB_CUSTOM"

# BEGIN imac-headless-igpu
menuentry "Unlock Intel iGPU (apple_set_os)" {
    insmod part_gpt
    insmod fat
    insmod chain
    search --no-floppy --set=apple_esp --file /EFI/custom/apple_set_os.efi
    chainloader (${apple_esp})/EFI/custom/apple_set_os.efi
}
# END imac-headless-igpu
EOF
    printf '[5/6] Added manual GRUB entry to %s\n' "$GRUB_CUSTOM"
else
    printf '[5/6] Manual GRUB entry already present in %s (skipped)\n' "$GRUB_CUSTOM"
fi

update-grub

# Final verification of generated grub.cfg
grep -Fq "$DISPLAY_PARAM" /boot/grub/grub.cfg || die "$DISPLAY_PARAM missing from /boot/grub/grub.cfg"
grep -Fq "$VBT_PARAM" /boot/grub/grub.cfg || die "$VBT_PARAM missing from /boot/grub/grub.cfg"
grep -Fq "$BACKLIGHT_PARAM" /boot/grub/grub.cfg || die "$BACKLIGHT_PARAM missing from /boot/grub/grub.cfg"
grep -Fq 'Unlock Intel iGPU (apple_set_os)' /boot/grub/grub.cfg || die "Manual entry missing from /boot/grub/grub.cfg"

# 6. Install ppa:ernstp/mesarc and upgrade Mesa if system Mesa is below 26.3
get_mesa_version() {
    for pkg in mesa-vulkan-drivers libgl1-mesa-dri libegl-mesa0 libgbm1; do
        if dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -Fq 'install ok installed'; then
            dpkg-query -W -f='${Version}\n' "$pkg"
            return 0
        fi
    done
    return 1
}

MESA_VER=$(get_mesa_version || true)
MESA_UPSTREAM="${MESA_VER#*:}"

if [ -z "$MESA_VER" ] || dpkg --compare-versions "$MESA_UPSTREAM" lt "$MESA_MIN"; then
    printf '[6/6] Mesa %s is below 26.3; adding %s and upgrading...\n' "${MESA_VER:-not-installed}" "$MESA_PPA"
    if ! command -v add-apt-repository >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y software-properties-common
    fi
    add-apt-repository -y "$MESA_PPA"
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    NEW_MESA_VER=$(get_mesa_version || true)
    printf '      Mesa version is now %s\n' "${NEW_MESA_VER:-unknown}"
else
    printf '[6/6] Mesa %s is already at least 26.3 (skipped %s)\n' "$MESA_VER" "$MESA_PPA"
fi

printf '\nDone. Safe test procedure:\n'
printf '  1. Reboot into the GRUB menu.\n'
printf '  2. Select "Unlock Intel iGPU (apple_set_os)" -> it returns to GRUB.\n'
printf '  3. Boot your normal Ubuntu entry.\n'
printf '  4. After login run finalize-imac-igpu.sh\n'
