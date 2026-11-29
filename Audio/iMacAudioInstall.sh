#!/bin/bash

# Resolve script directory so relative paths work regardless of where the script is invoked from
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Get the current username and home directory
USER_NAME=$(whoami)
USER_HOME=$HOME

echo "--- Audio Configuration Installer ---"
echo "Targeting user: $USER_NAME"
echo "Targeting home: $USER_HOME"
echo "-------------------------------------"

# Function to copy files and create directories
install_file() {
    local src=$1
    local dest=$2

    if [ -f "$src" ]; then
        echo "Installing $(basename "$src") to $dest..."
        mkdir -p "$(dirname "$dest")"
        cp "$src" "$dest"
    else
        echo "Warning: Source file '$src' not found. Skipping."
    fi
}

# 1. Model detection (runs first to select 4K vs 5K assets)
PRODUCT_NAME=$(cat /sys/class/dmi/id/product_name 2>/dev/null || sudo dmidecode -s system-product-name 2>/dev/null || echo "")
PRODUCT_NAME=$(echo "$PRODUCT_NAME" | xargs)

case "$PRODUCT_NAME" in
    # Retina 4K 21.5-inch iMacs: Late 2015 (16,2), 2017 (18,2), 2019 (19,2)
    iMac16,2|iMac18,2|iMac19,2)
        IMAC_TYPE="4K"
        CONF_FILE="4KiMacAudio.conf"
        FIR_SUBDIR="4K-FIRs"
        ;;
    # Retina 5K 27-inch iMacs: 2014/2015 (15,1), Late 2015 (17,1), 2017 (18,3), 2019 (19,1)
    iMac15,1|iMac17,1|iMac18,3|iMac19,1)
        IMAC_TYPE="5K"
        CONF_FILE="5KiMacAudio.conf"
        FIR_SUBDIR="5K-FIRs"
        ;;
    *)
        echo "Error: Unsupported or unrecognized iMac model '${PRODUCT_NAME:-unknown}'."
        echo "Supported 4K iMacs: iMac16,2, iMac18,2, iMac19,2"
        echo "Supported 5K iMacs: iMac15,1, iMac17,1, iMac18,3, iMac19,1"
        exit 1
        ;;
esac

echo "Detected $IMAC_TYPE iMac: $PRODUCT_NAME"

# 2. Check and install required LV2 plugin packages (Debian/Ubuntu)
REQUIRED_PKGS=("bankstown-lv2" "lsp-plugins-lv2")
MISSING_PKGS=()

if command -v apt-get >/dev/null 2>&1; then
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
            MISSING_PKGS+=("$pkg")
        fi
    done

    if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
        echo "Installing missing LV2 packages: ${MISSING_PKGS[*]}..."
        sudo apt-get update && sudo apt-get install -y "${MISSING_PKGS[@]}"
    else
        echo "Required LV2 packages (${REQUIRED_PKGS[*]}) are already installed."
    fi
else
    echo "Warning: 'apt-get' not found. Please install ${REQUIRED_PKGS[*]} manually."
fi

# 3. User-level PipeWire Config (remove legacy iMacAudio.conf if present)
PW_CONF_DIR="$USER_HOME/.config/pipewire/pipewire.conf.d"
LEGACY_CONF="$PW_CONF_DIR/iMacAudio.conf"

if [ -f "$LEGACY_CONF" ]; then
    echo "Removing legacy config $LEGACY_CONF..."
    rm -f "$LEGACY_CONF"
fi

install_file "$SCRIPT_DIR/$CONF_FILE" "$PW_CONF_DIR/$CONF_FILE"

# 4. System-level FIR/IRS files (Requires sudo)
IRS_DIR="/usr/share/imac-audio"
FIR_DIR="$SCRIPT_DIR/$FIR_SUBDIR"
echo "Preparing to install system-level FIR files from $FIR_SUBDIR..."

if [ -d "$FIR_DIR" ]; then
    sudo mkdir -p "$IRS_DIR"

    shopt -s nullglob nocaseglob
    wav_files=("$FIR_DIR"/*.wav)
    shopt -u nullglob nocaseglob

    if [ ${#wav_files[@]} -gt 0 ]; then
        for irs_file in "${wav_files[@]}"; do
            filename=$(basename "$irs_file")
            echo "Installing $FIR_SUBDIR/$filename to $IRS_DIR/$filename..."
            sudo cp "$irs_file" "$IRS_DIR/$filename"
        done
    else
        echo "Warning: No .wav files found in '$FIR_DIR'. Skipping."
    fi
else
    echo "Warning: Source directory '$FIR_DIR' not found. Skipping."
fi

# 5. Model-specific kernel/driver configuration
REBOOT_NEEDED=0

if [ "$PRODUCT_NAME" = "iMac17,1" ]; then
    MODPROBE_FILE="/etc/modprobe.d/imac_local.conf"
    MODPROBE_LINE="options snd-hda-intel model=imac27"

    if [ -f "$MODPROBE_FILE" ] && grep -Fxq "$MODPROBE_LINE" "$MODPROBE_FILE"; then
        echo "ALSA option already present in $MODPROBE_FILE. Skipping addition."
    else
        echo "Adding snd-hda-intel model option to $MODPROBE_FILE..."
        echo "$MODPROBE_LINE" | sudo tee -a "$MODPROBE_FILE" > /dev/null
        REBOOT_NEEDED=1
    fi
# 2017 and 2019 4K/5K iMacs (CS8409 codec): iMac18,2/18,3 (2017), iMac19,1/19,2 (2019)
elif [[ "$PRODUCT_NAME" =~ ^iMac(18,2|18,3|19,1|19,2)$ ]]; then
    echo "----------------------------------------------------------------------"
    echo "NOTICE: Detected 2017 or 2019 $IMAC_TYPE iMac ($PRODUCT_NAME)."
    echo "Please ensure you have installed the custom audio driver from:"
    echo "https://github.com/davidjo/snd_hda_macbookpro"
    echo "----------------------------------------------------------------------"
fi

echo "-------------------------------------"
echo "Installation complete!"

if [ "$REBOOT_NEEDED" -eq 1 ]; then
    echo ""
    echo "Kernel audio parameters were modified for your iMac ($PRODUCT_NAME)."
    read -rp "A reboot is required for these settings to apply. Reboot now? [y/N]: " answer
    if [[ "$answer" =~ ^[Yy]$ ]]; then
        echo "Rebooting system..."
        sudo reboot
    else
        echo "Please remember to restart your computer manually later."
    fi
else
    echo "To apply changes, restart PipeWire and WirePlumber using:"
    echo "systemctl --user restart pipewire wireplumber"
fi
