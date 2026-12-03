#!/bin/sh
set -eu

# Post-boot verification and finalization for install-imac-igpu.sh on Ubuntu 26.10.
# 1. Verifies PCI 00:02.0 (lspci), clean headless i915 init (dmesg + zero Intel
#    connectors), and /dev/dri/by-path/pci-0000:00:02.0-render.
# 2. Installs intel-media-va-driver-non-free and vainfo (if missing), then
#    verifies Intel iHD VA-API via vainfo.
# 3. On success: replaces the manual GRUB entry with automatic guarded boot unlock.
# 4. On any failure: rolls back all changes made by the first script.

VBT_NAME="imac-headless.vbt"
VBT_DEST="/usr/lib/firmware/i915/$VBT_NAME"
VBT_PARAM="i915.vbt_firmware=i915/$VBT_NAME"
DISPLAY_PARAM="i915.disable_display=1"

EFI_DIR="/boot/efi/EFI/custom"
EFI_DEST="$EFI_DIR/apple_set_os.efi"

GRUB_DEFAULT="/etc/default/grub"
GRUB_BACKUP="/etc/default/grub.bak.imac-igpu"
GRUB_CUSTOM="/etc/grub.d/40_custom"
GRUB_BEGIN="# BEGIN imac-headless-igpu"
GRUB_END="# END imac-headless-igpu"

DRACUT_CONF="/etc/dracut.conf.d/imac-vbt.conf"
INITRAMFS_HOOK="/etc/initramfs-tools/hooks/imac-vbt"
RENDER_NODE="/dev/dri/by-path/pci-0000:00:02.0-render"

TMP_FILE=""

cleanup() {
    rm -f "$TMP_FILE"
}
trap cleanup EXIT HUP INT TERM

die() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

[ "$(id -u)" -eq 0 ] || die "Run this script with sudo or as root."

strip_custom_block() {
    TMP_FILE=$(mktemp /etc/grub.d/40_custom.XXXXXX)
    awk -v begin="$GRUB_BEGIN" -v end="$GRUB_END" '
        BEGIN { skip = 0 }
        $0 == begin { skip = 1; next }
        $0 == end   { skip = 0; next }
        !skip       { print }
    ' "$GRUB_CUSTOM" > "$TMP_FILE"
    chmod 0755 "$TMP_FILE"
    mv "$TMP_FILE" "$GRUB_CUSTOM"
    TMP_FILE=""
}

remove_grub_param() {
    param="$1"
    TMP_FILE=$(mktemp /etc/default/grub.XXXXXX)
    awk -v param="$param" '
        /^[ \t]*GRUB_CMDLINE_LINUX_DEFAULT=/ {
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
            n = split(val, parts, /[ \t]+/)
            out = ""
            for (i = 1; i <= n; i++) {
                if (parts[i] != "" && parts[i] != param) {
                    out = (out == "" ? parts[i] : out " " parts[i])
                }
            }
            print "GRUB_CMDLINE_LINUX_DEFAULT=" quote out quote
            next
        }
        { print }
    ' "$GRUB_DEFAULT" > "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    mv "$TMP_FILE" "$GRUB_DEFAULT"
    TMP_FILE=""
}

rollback() {
    reason="$1"
    printf '\n[FAIL] %s\n' "$reason" >&2
    printf 'Rolling back all changes made by the first script...\n' >&2

    # 1. Remove installed VBT blob
    rm -f "$VBT_DEST"
    rmdir /usr/lib/firmware/i915 2>/dev/null || true

    # 2. Remove initramfs hook/dracut config and rebuild initrd
    rm -f "$DRACUT_CONF" "$INITRAMFS_HOOK"
    if command -v update-initramfs >/dev/null 2>&1; then
        update-initramfs -u -k all || true
    fi

    # 3. Restore /etc/default/grub from backup (or strip parameters if backup missing)
    if [ -f "$GRUB_BACKUP" ]; then
        mv "$GRUB_BACKUP" "$GRUB_DEFAULT"
        chmod 0644 "$GRUB_DEFAULT"
    elif [ -f "$GRUB_DEFAULT" ]; then
        remove_grub_param "$DISPLAY_PARAM"
        remove_grub_param "$VBT_PARAM"
    fi

    # 4. Remove apple_set_os.efi from ESP
    rm -f "$EFI_DEST"
    rmdir "$EFI_DIR" 2>/dev/null || true

    # 5. Remove custom GRUB block from /etc/grub.d/40_custom
    if [ -f "$GRUB_CUSTOM" ]; then
        strip_custom_block
    fi

    # 6. Regenerate grub.cfg
    if command -v update-grub >/dev/null 2>&1; then
        update-grub || true
    fi

    printf 'Rollback complete. Reboot to return to your original configuration.\n' >&2
    exit 1
}

# --- Verification 1: lspci ---
printf '[1/5] Checking PCI device 00:02.0...\n'
LSPCI_OUT=$(lspci -nn -s 00:02.0 2>/dev/null || true)
printf '      %s\n' "${LSPCI_OUT:-<none>}"
printf '%s\n' "$LSPCI_OUT" | grep -q '\[8086:' || rollback "Intel iGPU not detected at PCI 00:02.0."

# --- Verification 2: dmesg, cmdline, driver binding, and zero Intel outputs ---
printf '[2/5] Checking i915 kernel log and headless state...\n'
CMDLINE=$(cat /proc/cmdline)
case " $CMDLINE " in
    *" $DISPLAY_PARAM "*) ;;
    *) rollback "$DISPLAY_PARAM missing from /proc/cmdline." ;;
esac
case " $CMDLINE " in
    *" $VBT_PARAM "*) ;;
    *) rollback "$VBT_PARAM missing from /proc/cmdline." ;;
esac

DRIVER_LINK=$(readlink -f /sys/bus/pci/devices/0000:00:02.0/driver 2>/dev/null || true)
[ "$(basename -- "$DRIVER_LINK")" = "i915" ] || rollback "PCI 00:02.0 is not bound to the i915 driver."

DMESG_OUT=$(dmesg | grep -iE 'vbt|disable_display|i915' || true)
printf '%s\n' "$DMESG_OUT" | sed 's/^/      /'
if printf '%s\n' "$DMESG_OUT" | grep -qiE 'Generating default VBT|Failed to load VBT|Unable to load firmware|probe with driver i915 failed'; then
    rollback "dmesg reported a VBT fallback or i915 probe error."
fi

for status_file in /sys/bus/pci/devices/0000:00:02.0/drm/card*/card*-*/status; do
    [ -f "$status_file" ] || continue
    if [ "$(cat "$status_file" 2>/dev/null || true)" = "connected" ]; then
        rollback "i915 exposed a connected phantom display ($status_file)."
    fi
done

[ -c "$RENDER_NODE" ] || rollback "Intel DRM render node $RENDER_NODE was not created."

# --- Install Intel non-free VA-API driver and vainfo if missing ---
printf '[3/5] Checking intel-media-va-driver-non-free and vainfo...\n'
PKGS=""
if ! dpkg-query -W -f='${Status}\n' intel-media-va-driver-non-free 2>/dev/null | grep -Fq 'install ok installed'; then
    PKGS="intel-media-va-driver-non-free"
fi
if ! command -v vainfo >/dev/null 2>&1; then
    PKGS="${PKGS:+$PKGS }vainfo"
fi

if [ -n "$PKGS" ]; then
    printf '      Installing missing package(s): %s\n' "$PKGS"
    if ! DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
        rollback "apt-get update failed."
    fi
    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y $PKGS; then
        rollback "Failed to install $PKGS (ensure Ubuntu's universe/multiverse repositories are enabled)."
    fi
else
    printf '      intel-media-va-driver-non-free and vainfo are already installed (skipped)\n'
fi

# --- Verification 3: vainfo on Intel render node ---
printf '[4/5] Verifying Intel iHD VA-API via vainfo...\n'
VAINFO_RC=0
VAINFO_OUT=$(LIBVA_DRIVER_NAME=iHD vainfo --display drm --device "$RENDER_NODE" 2>&1) || VAINFO_RC=$?
printf '%s\n' "$VAINFO_OUT" | sed 's/^/      /'

[ "$VAINFO_RC" -eq 0 ] || rollback "vainfo exited with status $VAINFO_RC."
printf '%s\n' "$VAINFO_OUT" | grep -q 'Intel iHD driver' || rollback "vainfo did not load the Intel iHD driver."
printf '%s\n' "$VAINFO_OUT" | grep -q 'VAEntrypointVLD' || rollback "vainfo reported no hardware decode entrypoints."

# --- Switch manual GRUB entry to automatic guarded boot unlock ---
printf '[5/5] Converting manual GRUB entry to automatic boot unlock...\n'
[ -f "$EFI_DEST" ] || rollback "Expected EFI binary missing at $EFI_DEST."

if [ ! -f "$GRUB_CUSTOM" ]; then
    cat <<'EOF' > "$GRUB_CUSTOM"
#!/bin/sh
exec tail -n +3 $0
# Custom GRUB menu entries
EOF
    chmod 0755 "$GRUB_CUSTOM"
fi

strip_custom_block

cat <<'EOF' >> "$GRUB_CUSTOM"
# BEGIN imac-headless-igpu
insmod part_gpt
insmod fat
insmod chain
search --no-floppy --set=apple_esp --file /EFI/custom/apple_set_os.efi
if [ -n "$apple_esp" ]; then
    chainloader (${apple_esp})/EFI/custom/apple_set_os.efi
    boot
fi
# END imac-headless-igpu
EOF

update-grub || rollback "update-grub failed after updating $GRUB_CUSTOM."

if grep -Fq 'Unlock Intel iGPU (apple_set_os)' /boot/grub/grub.cfg; then
    rollback "Manual GRUB entry is still present in /boot/grub/grub.cfg."
fi
grep -Fq 'chainloader (${apple_esp})/EFI/custom/apple_set_os.efi' /boot/grub/grub.cfg \
    || rollback "Automatic unlock entry missing from /boot/grub/grub.cfg."

printf '\nAll checks passed. Intel HD Graphics VA-API is active and automatic GRUB unlock is enabled.\n'
printf 'Reboot normally (no manual GRUB selection needed) and re-check with:\n'
printf '  lspci -nn -s 00:02.0\n'
