#!/bin/bash

# Resolve script directory so relative paths work regardless of where the script is invoked from
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Get the current username and home directory
USER_NAME=$(whoami)
USER_HOME=$HOME

TARGET_PROFILE="output:analog-surround-40+input:analog-stereo"
TARGET_PROFILE_LABEL="Analogue Surround 4.0 Output + Analogue Stereo Input"
TARGET_SINK_NAME="iMac Speakers"
TARGET_SINK_NODE="audio_effect.iMac-convolver"
TARGET_SINK_VOLUME="0.50"
TARGET_MIC_LABEL="iMac Microphone"
HW_SINK_NAME="Built-in Audio Analogue Surround 4.0"
HW_SINK_NODE="analog-surround-40"
HW_SINK_VOLUME="1.0"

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

# Find PCI ALSA device ID, profile index, and whether the 4.0 profile is already active
find_profile_info() {
    command -v pw-dump >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1

    pw-dump 2>/dev/null | python3 -c '
import json, sys

target = sys.argv[1]
try:
    objs = json.load(sys.stdin)
except Exception:
    sys.exit(0)

for obj in objs:
    if obj.get("type") != "PipeWire:Interface:Device":
        continue
    info = obj.get("info") or {}
    props = info.get("props") or {}
    if props.get("media.class") != "Audio/Device":
        continue
    dev_name = props.get("device.name", "")
    if not dev_name.startswith("alsa_card.pci-"):
        continue
    params = info.get("params") or {}
    active = params.get("Profile") or []
    active_name = active[0].get("name", "") if active and isinstance(active[0], dict) else ""
    for prof in params.get("EnumProfile") or []:
        if prof.get("name") == target and prof.get("available") != "no":
            already = "1" if active_name == target else "0"
            print(obj["id"], prof["index"], already)
            sys.exit(0)
' "$1"
}

# Find an Audio Sink ID by description or node.name across Sinks: and Filters:
find_sink_id() {
    local target_desc="$1"
    local target_node="$2"
    { wpctl status 2>/dev/null; wpctl status -n 2>/dev/null; } | awk -v desc="$target_desc" -v node="$target_node" '
        /^Audio/ { in_audio = 1; section = ""; next }
        /^[A-Z]/ && !/^Audio/ { in_audio = 0; section = "" }
        in_audio && /Sinks:/ { section = "sinks"; next }
        in_audio && /Filters:/ { section = "filters"; next }
        in_audio && /(Devices:|Sources:|Streams:|Endpoints:)/ { section = ""; next }
        section == "sinks" && ((desc != "" && index($0, desc) > 0) || (node != "" && index($0, node) > 0)) {
            if (match($0, /[0-9]+\./)) {
                print substr($0, RSTART, RLENGTH - 1)
                exit
            }
        }
        section == "filters" && index($0, "[Audio/Sink]") > 0 && ((node != "" && index($0, node) > 0) || (desc != "" && index($0, desc) > 0)) {
            if (match($0, /[0-9]+\./)) {
                print substr($0, RSTART, RLENGTH - 1)
                exit
            }
        }
    '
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

# 2. Prerequisite driver checks
if [[ "$PRODUCT_NAME" =~ ^iMac(18,2|18,3|19,1|19,2)$ ]]; then
    echo "----------------------------------------------------------------------"
    echo "NOTICE: Detected 2017 or 2019 $IMAC_TYPE iMac ($PRODUCT_NAME)."
    echo "This model requires the custom audio driver from:"
    echo "https://github.com/davidjo/snd_hda_macbookpro"
    echo "----------------------------------------------------------------------"
    read -rp "Have you already installed the snd_hda_macbookpro driver? [y/N]: " driver_installed
    if [[ ! "$driver_installed" =~ ^[Yy]$ ]]; then
        echo "Please install snd_hda_macbookpro first, then re-run this script. Exiting."
        exit 1
    fi
elif [ "$PRODUCT_NAME" = "iMac17,1" ]; then
    echo "----------------------------------------------------------------------"
    echo "NOTICE: Detected Late 2015 $IMAC_TYPE iMac ($PRODUCT_NAME)."
    echo "This model requires the custom audio driver from:"
    echo "https://github.com/taprobane99/iMac5KLinux#driver"
    echo "----------------------------------------------------------------------"
    read -rp "Have you already installed the custom audio driver? [y/N]: " driver_installed
    if [[ ! "$driver_installed" =~ ^[Yy]$ ]]; then
        echo "Please install the custom audio driver first, then re-run this script. Exiting."
        exit 1
    fi
fi

# 3. Check and install required LV2 plugin packages (Debian/Ubuntu)
REQUIRED_PKGS=("bankstown-lv2" "lsp-plugins-lv2" "pavucontrol")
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

# 4. User-level PipeWire Config (remove legacy iMacAudio.conf if present)
PW_CONF_DIR="$USER_HOME/.config/pipewire/pipewire.conf.d"
LEGACY_CONF="$PW_CONF_DIR/iMacAudio.conf"

if [ -f "$LEGACY_CONF" ]; then
    echo "Removing legacy config $LEGACY_CONF..."
    rm -f "$LEGACY_CONF"
fi

install_file "$SCRIPT_DIR/$CONF_FILE" "$PW_CONF_DIR/$CONF_FILE"

# 5. User-level WirePlumber Config (no-pause + automatic sink priority switching)
WP_CONF_DIR="$USER_HOME/.config/wireplumber/wireplumber.conf.d"
WP_CONF_FILE="$WP_CONF_DIR/50-nopause.conf"
WP_PRIO_FILE="$WP_CONF_DIR/51-imac-priorities.conf"
mkdir -p "$WP_CONF_DIR"

echo "Installing 50-nopause.conf to $WP_CONF_FILE..."
cat <<'EOF' > "$WP_CONF_FILE"
wireplumber.settings = {
  linking.pause-playback = false
}
EOF

echo "Installing 51-imac-priorities.conf to $WP_PRIO_FILE..."
cat <<'EOF' > "$WP_PRIO_FILE"
monitor.alsa.rules = [
  {
    matches = [
      {
        node.name = "~alsa_output.pci-.*\\.analog-stereo$"
      }
      {
        node.name = "~alsa_output.pci-.*\\.iec958-stereo$"
      }
    ]
    actions = {
      update-props = {
        priority.driver = 2000
        priority.session = 2000
      }
    }
  }
]
EOF

# 6. User-level ALSA Card Profile overrides (mic label + iMac17,1 jack rules)
ACP_SYS_PATHS="/usr/share/alsa-card-profile/mixer/paths"
ACP_USER_PATHS="$USER_HOME/.config/alsa-card-profile/mixer/paths"
mkdir -p "$ACP_USER_PATHS"
if [ "$PRODUCT_NAME" = "iMac17,1" ]; then
    echo "Installing iMac17,1 ALSA Card Profile overrides to $ACP_USER_PATHS..."

    if [ -f "$ACP_SYS_PATHS/iec958-stereo-output.conf" ]; then
        cp "$ACP_SYS_PATHS/iec958-stereo-output.conf" "$ACP_USER_PATHS/iec958-stereo-output.conf"
        if ! grep -Fq "[Jack SPDIF]" "$ACP_USER_PATHS/iec958-stereo-output.conf"; then
            cat <<'EOF' >> "$ACP_USER_PATHS/iec958-stereo-output.conf"

[Jack SPDIF]
state.plugged = yes
state.unplugged = no
EOF
        fi
    fi

    for path_file in analog-output.conf.common analog-output-speaker.conf; do
        if [ -f "$ACP_SYS_PATHS/$path_file" ]; then
            cp "$ACP_SYS_PATHS/$path_file" "$ACP_USER_PATHS/$path_file"
            if ! grep -Fq "[Jack SPDIF]" "$ACP_USER_PATHS/$path_file"; then
                cat <<'EOF' >> "$ACP_USER_PATHS/$path_file"

[Jack SPDIF]
state.plugged = no
state.unplugged = unknown
EOF
            fi
        fi
    done
fi

if [ -f "$ACP_SYS_PATHS/analog-input-internal-mic.conf" ]; then
    echo "Installing analog-input-internal-mic.conf ('$TARGET_MIC_LABEL') to $ACP_USER_PATHS..."
    awk -v desc="$TARGET_MIC_LABEL" '
        function flush_gen() {
            if (!has_desc) print "description = " desc
            if (!has_type) print "type = mic"
        }
        /^\[General\][ \t]*$/ { in_gen = 1; has_desc = 0; has_type = 0; print; next }
        in_gen && /^\[/ { flush_gen(); in_gen = 0 }
        in_gen && /^[ \t]*description[ \t]*=/ { print "description = " desc; has_desc = 1; next }
        in_gen && /^[ \t]*type[ \t]*=/ { has_type = 1 }
        { print }
        END { if (in_gen) flush_gen() }
    ' "$ACP_SYS_PATHS/analog-input-internal-mic.conf" > "$ACP_USER_PATHS/analog-input-internal-mic.conf"
    if [ "$PRODUCT_NAME" = "iMac17,1" ] && ! grep -Fq "[Jack Headset Mic]" "$ACP_USER_PATHS/analog-input-internal-mic.conf"; then
        cat <<'EOF' >> "$ACP_USER_PATHS/analog-input-internal-mic.conf"

[Jack Headset Mic]
state.plugged = no
state.unplugged = unknown
EOF
    fi
fi

# 7. System-level FIR/IRS files (Requires sudo)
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

echo "-------------------------------------"
echo "Installation complete!"
echo "Restarting PipeWire and WirePlumber..."

SERVICES=(pipewire wireplumber)
if systemctl --user is-active --quiet pipewire-pulse.service 2>/dev/null; then
    SERVICES+=(pipewire-pulse)
fi

# Clear any hard-pinned default sink so priority-based speaker/HP/TOSLINK auto-switching works
WP_DEFAULT_NODES="$USER_HOME/.local/state/wireplumber/default-nodes"
if [ -f "$WP_DEFAULT_NODES" ] && grep -q '^default\.configured\.audio\.sink=' "$WP_DEFAULT_NODES"; then
    echo "Clearing hard-pinned default.configured.audio.sink from WirePlumber state..."
    systemctl --user stop wireplumber 2>/dev/null || true
    sed -i '/^default\.configured\.audio\.sink=/d' "$WP_DEFAULT_NODES"
fi

if systemctl --user restart "${SERVICES[@]}"; then
    if command -v wpctl >/dev/null 2>&1; then
        echo "Checking Built-in Audio for profile '$TARGET_PROFILE_LABEL'..."
        PROFILE_INFO=""
        for _ in $(seq 1 20); do
            PROFILE_INFO=$(find_profile_info "$TARGET_PROFILE")
            if [ -n "$PROFILE_INFO" ]; then
                break
            fi
            sleep 0.5
        done

        if [ -n "$PROFILE_INFO" ]; then
            read -r DEV_ID PROFILE_IDX ALREADY_ACTIVE <<< "$PROFILE_INFO"
            if [ "$ALREADY_ACTIVE" = "1" ]; then
                echo "Built-in Audio (ID: $DEV_ID) is already set to '$TARGET_PROFILE_LABEL'."
            elif wpctl set-profile "$DEV_ID" "$PROFILE_IDX"; then
                echo "Set Built-in Audio (ID: $DEV_ID) profile to '$TARGET_PROFILE_LABEL' (index: $PROFILE_IDX)."
            else
                echo "Warning: Failed to set Built-in Audio profile to '$TARGET_PROFILE_LABEL'."
            fi
        else
            echo "Note: Profile '$TARGET_PROFILE_LABEL' is not currently active (headphones or optical TOSLINK may be plugged in)."
        fi

        echo "Waiting for '$TARGET_SINK_NAME' and '$HW_SINK_NAME' sinks..."
        SINK_ID=""
        HW_SINK_ID=""
        for _ in $(seq 1 20); do
            SINK_ID=$(find_sink_id "$TARGET_SINK_NAME" "$TARGET_SINK_NODE")
            HW_SINK_ID=$(find_sink_id "$HW_SINK_NAME" "$HW_SINK_NODE")
            if [ -n "$SINK_ID" ] && { [ -n "$HW_SINK_ID" ] || [ -z "$PROFILE_INFO" ]; }; then
                break
            fi
            sleep 0.5
        done

        # Brief settle delay so WirePlumber finishes restoring hardware routes first
        sleep 1
        SINK_ID=$(find_sink_id "$TARGET_SINK_NAME" "$TARGET_SINK_NODE")
        HW_SINK_ID=$(find_sink_id "$HW_SINK_NAME" "$HW_SINK_NODE")

        if [ -n "$SINK_ID" ]; then
            if wpctl set-volume "$SINK_ID" "$TARGET_SINK_VOLUME"; then
                echo "Set '$TARGET_SINK_NAME' (ID: $SINK_ID) volume to 50%."
            else
                echo "Warning: Failed to set '$TARGET_SINK_NAME' volume."
            fi
            echo "Automatic default sink switching enabled via WirePlumber priorities (no hard-pinned default sink)."
        else
            echo "Warning: Timed out waiting for '$TARGET_SINK_NAME' to appear in PipeWire."
            echo "Run 'wpctl status' or 'journalctl --user -u pipewire -n 30' to check for config errors."
        fi

        if [ -n "$HW_SINK_ID" ]; then
            if wpctl set-volume "$HW_SINK_ID" "$HW_SINK_VOLUME"; then
                echo "Set '$HW_SINK_NAME' (ID: $HW_SINK_ID) volume to 100%."
            else
                echo "Warning: Failed to set volume on '$HW_SINK_NAME'."
            fi
        elif [ -n "$PROFILE_INFO" ]; then
            echo "Warning: Could not find '$HW_SINK_NAME' to set volume."
        fi
    else
        echo "Warning: 'wpctl' not found. Use the Volume Control app to set the profile and volumes manually."
    fi
else
    echo "Warning: Failed to restart PipeWire/WirePlumber. Run manually:"
    echo "systemctl --user restart pipewire wireplumber"
fimm
