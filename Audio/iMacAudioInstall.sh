#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}"

TARGET_PROFILE="output:analog-surround-40+input:analog-stereo"
TARGET_PROFILE_LABEL="Analog Surround 4.0 Output + Analog Stereo Input"
TARGET_SINK_NAME="iMac Speakers"
TARGET_SINK_NODE="audio_effect.iMac-convolver"
TARGET_SINK_VOLUME="0.50"
TARGET_MIC_LABEL="iMac Microphone"
HW_SINK_NAME="Built-in Audio Analog Surround 4.0"
HW_SINK_VOLUME="1.0"

echo "--- Audio Configuration Installer ---"
echo "Targeting user: $(id -un) ($HOME)"
echo "-------------------------------------"

detect_hda_pci() {
    local card id
    for card in /sys/class/sound/card*; do
        [ -r "$card/id" ] && [ -L "$card/device" ] || continue
        read -r id < "$card/id"
        if [ "$id" = "PCH" ]; then
            basename "$(readlink -f "$card/device")"
            return 0
        fi
    done
    case "$PRODUCT_NAME" in
        iMac15,1|iMac16,2) echo "0000:00:1b.0" ;;
        *)                 echo "0000:00:1f.3" ;;
    esac
}

find_profile_info() {
    command -v pw-dump >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || return 1
    pw-dump 2>/dev/null | python3 -c '
import json, sys
try: objs = json.load(sys.stdin)
except Exception: sys.exit(0)
target_prof, target_card = sys.argv[1], sys.argv[2]
for o in objs:
    info = o.get("info") or {}
    props = info.get("props") or {}
    dev_name = props.get("device.name") or ""
    if o.get("type") != "PipeWire:Interface:Device" or props.get("media.class") != "Audio/Device":
        continue
    if target_card:
        if dev_name != target_card:
            continue
    elif not dev_name.startswith("alsa_card.pci-"):
        continue
    params = info.get("params") or {}
    cur = (params.get("Profile") or [{}])[0]
    cur_name = cur.get("name", "") if isinstance(cur, dict) else ""
    for p in params.get("EnumProfile") or []:
        if p.get("name") == target_prof and p.get("available") != "no":
            print(o["id"], p["index"], int(cur_name == target_prof))
            sys.exit(0)
' "$1" "$2"
}

find_sink_id() {
    { wpctl status -n 2>/dev/null; wpctl status 2>/dev/null; } | awk -v desc="$1" -v node="$2" '
        /^Audio/ { in_audio = 1; section = ""; next }
        /^[A-Z]/ { in_audio = 0; section = "" }
        in_audio && /Sinks:/ { section = "sinks"; next }
        in_audio && /Filters:/ { section = "filters"; next }
        in_audio && /(Devices:|Sources:|Streams:|Endpoints:)/ { section = ""; next }
        (section == "sinks" || (section == "filters" && index($0, "[Audio/Sink]"))) && \
        ((node != "" && index($0, node)) || (desc != "" && index($0, desc))) && \
        match($0, /[0-9]+\./) { print substr($0, RSTART, RLENGTH - 1); exit }
    '
}

set_sink_vol() {
    if wpctl set-volume "$1" "$2"; then
        echo "Set '$4' (ID: $1) volume to $3."
    else
        echo "Warning: Failed to set '$4' volume."
    fi
}

# 1. Model detection & prerequisite driver check
read -r PRODUCT_NAME <<< "$(cat /sys/class/dmi/id/product_name 2>/dev/null || sudo dmidecode -s system-product-name 2>/dev/null)" || true

case "$PRODUCT_NAME" in
    iMac16,2|iMac18,2|iMac19,2)          IMAC_TYPE="4K" ;;
    iMac15,1|iMac17,1|iMac18,3|iMac19,1) IMAC_TYPE="5K" ;;
    *)
        echo "Error: Unsupported or unrecognized iMac model '${PRODUCT_NAME:-unknown}'."
        echo "Supported 4K: iMac16,2, iMac18,2, iMac19,2 | 5K: iMac15,1, iMac17,1, iMac18,3, iMac19,1"
        exit 1 ;;
esac

CONF_FILE="${IMAC_TYPE}iMacAudio.conf"
FIR_SUBDIR="${IMAC_TYPE}-FIRs"
HDA_PCI="$(detect_hda_pci)"
HDA_PCI_NODE="${HDA_PCI//:/_}"
HDA_CARD_NAME="alsa_card.pci-${HDA_PCI_NODE}"
HW_SINK_NODE="alsa_output.pci-${HDA_PCI_NODE}.analog-surround-40"
echo "Detected $IMAC_TYPE iMac: $PRODUCT_NAME (HDA PCI: $HDA_PCI)"

DRIVER_INFO=()
case "$PRODUCT_NAME" in
    iMac18,2|iMac18,3|iMac19,1|iMac19,2) DRIVER_INFO=("2017 or 2019" "the snd_hda_macbookpro driver" "https://github.com/davidjo/snd_hda_macbookpro") ;;
    iMac17,1)                            DRIVER_INFO=("Late 2015"    "the custom audio driver"       "https://github.com/taprobane99/iMac5KLinux#driver") ;;
esac
if ((${#DRIVER_INFO[@]})); then
    echo "----------------------------------------------------------------------"
    echo "NOTICE: Detected ${DRIVER_INFO[0]} $IMAC_TYPE iMac ($PRODUCT_NAME)."
    echo "This model requires the custom audio driver from:"
    echo "${DRIVER_INFO[2]}"
    echo "----------------------------------------------------------------------"
    read -rp "Have you already installed ${DRIVER_INFO[1]}? [y/N]: " driver_installed
    if [[ ! "$driver_installed" =~ ^[Yy]$ ]]; then
        echo "Please install ${DRIVER_INFO[1]} first, then re-run this script. Exiting."
        exit 1
    fi
fi

# 2. Check and install required LV2 plugin packages (Debian/Ubuntu)
REQUIRED_PKGS=(bankstown-lv2 lsp-plugins-lv2 pavucontrol)
if command -v apt-get >/dev/null 2>&1; then
    MISSING_PKGS=()
    for pkg in "${REQUIRED_PKGS[@]}"; do
        dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed" || MISSING_PKGS+=("$pkg")
    done
    if ((${#MISSING_PKGS[@]})); then
        echo "Installing missing LV2 packages: ${MISSING_PKGS[*]}..."
        sudo apt-get update && sudo apt-get install -y "${MISSING_PKGS[@]}"
    else
        echo "Required LV2 packages (${REQUIRED_PKGS[*]}) are already installed."
    fi
else
    echo "Warning: 'apt-get' not found. Please install ${REQUIRED_PKGS[*]} manually."
fi

# 3. User-level PipeWire config (remove legacy iMacAudio.conf if present)
PW_CONF_DIR="$CONFIG_DIR/pipewire/pipewire.conf.d"
[ -f "$PW_CONF_DIR/iMacAudio.conf" ] && echo "Removing legacy config $PW_CONF_DIR/iMacAudio.conf..." && rm -f "$PW_CONF_DIR/iMacAudio.conf"
if [ -f "$SCRIPT_DIR/$CONF_FILE" ]; then
    echo "Installing $CONF_FILE to $PW_CONF_DIR/$CONF_FILE (target: $HW_SINK_NODE)..."
    mkdir -p "$PW_CONF_DIR"
    sed "s|\"alsa_output\.pci-[^\"]*\.analog-surround-40\"|\"$HW_SINK_NODE\"|" "$SCRIPT_DIR/$CONF_FILE" > "$PW_CONF_DIR/$CONF_FILE"
else
    echo "Warning: Source file '$SCRIPT_DIR/$CONF_FILE' not found. Skipping."
fi

# 4. User-level WirePlumber config (no-pause + automatic sink priority switching)
WP_CONF_DIR="$CONFIG_DIR/wireplumber/wireplumber.conf.d"
mkdir -p "$WP_CONF_DIR"
rm -f "$WP_CONF_DIR/50-nopause.conf"
echo "Installing WirePlumber configs to $WP_CONF_DIR..."
cat <<'EOF' > "$WP_CONF_DIR/50-no-pause.conf"
wireplumber.settings = {
  linking.pause-playback = false
}
EOF
cat <<'EOF' > "$WP_CONF_DIR/51-imac-priorities.conf"
monitor.alsa.rules = [
  {
    matches = [
      { node.name = "~alsa_output\\.pci-.*\\.analog-stereo$" }
    ]
    actions = {
      update-props = {
        priority.session = 2000
      }
    }
  }
  {
    matches = [
      { node.name = "~alsa_output\\.pci-.*\\.iec958-stereo$" }
    ]
    actions = {
      update-props = {
        priority.session = 2010
      }
    }
  }
]
EOF

# 5. User-level ALSA Card Profile overlays (mic label + iMac17,1 jack rules)
ACP_SYS_PATHS="/usr/share/alsa-card-profile/mixer/paths"
ACP_USER_PATHS="$CONFIG_DIR/alsa-card-profile/mixer/paths"
mkdir -p "$ACP_USER_PATHS"
# Remove obsolete full copy of analog-output.conf.common (absolute .include overlays below replace it)
rm -f "$ACP_USER_PATHS/analog-output.conf.common"

if [ "$PRODUCT_NAME" = "iMac17,1" ]; then
    echo "Installing iMac17,1 ALSA Card Profile overlays to $ACP_USER_PATHS..."
    if [ -f "$ACP_SYS_PATHS/analog-output-speaker.conf" ]; then
        cat <<EOF > "$ACP_USER_PATHS/analog-output-speaker.conf"
.include $ACP_SYS_PATHS/analog-output-speaker.conf

[Jack SPDIF]
state.plugged = no
state.unplugged = unknown
EOF
    fi
    if [ -f "$ACP_SYS_PATHS/iec958-stereo-output.conf" ]; then
        cat <<EOF > "$ACP_USER_PATHS/iec958-stereo-output.conf"
.include $ACP_SYS_PATHS/iec958-stereo-output.conf

[Jack SPDIF]
state.plugged = yes
state.unplugged = no
EOF
    fi
fi

if [ -f "$ACP_SYS_PATHS/analog-input-internal-mic.conf" ]; then
    echo "Installing analog-input-internal-mic.conf overlay ('$TARGET_MIC_LABEL') to $ACP_USER_PATHS..."
    cat <<EOF > "$ACP_USER_PATHS/analog-input-internal-mic.conf"
.include $ACP_SYS_PATHS/analog-input-internal-mic.conf

[General]
description = $TARGET_MIC_LABEL
type = mic
EOF
    if [ "$PRODUCT_NAME" = "iMac17,1" ]; then
        cat <<'EOF' >> "$ACP_USER_PATHS/analog-input-internal-mic.conf"

[Jack Headset Mic]
state.plugged = no
state.unplugged = unknown
EOF
    fi
fi

# 6. System-level FIR/IRS files (Requires sudo)
IRS_DIR="/usr/share/imac-audio"
FIR_DIR="$SCRIPT_DIR/$FIR_SUBDIR"
shopt -s nullglob nocaseglob
wav_files=("$FIR_DIR"/*.wav)
shopt -u nullglob nocaseglob
if ((${#wav_files[@]})); then
    echo "Installing ${#wav_files[@]} FIR file(s) from $FIR_SUBDIR to $IRS_DIR..."
    sudo mkdir -p "$IRS_DIR" && sudo cp "${wav_files[@]}" "$IRS_DIR/"
else
    echo "Warning: No .wav files found in '$FIR_DIR'. Skipping."
fi

# Clear hard-pinned default sink/source and stale onboard HDA routes so priority autoswitching works
WP_DEFAULT_NODES="$STATE_DIR/wireplumber/default-nodes"
WP_DEFAULT_ROUTES="$STATE_DIR/wireplumber/default-routes"
HDA_CARD_RE="${HDA_CARD_NAME//./\\.}"
NEED_WP_STOP=0
[ -f "$WP_DEFAULT_NODES" ] && grep -qE '^default\.configured\.audio\.(sink|source)' "$WP_DEFAULT_NODES" && NEED_WP_STOP=1
[ -f "$WP_DEFAULT_ROUTES" ] && grep -q "^${HDA_CARD_RE}:" "$WP_DEFAULT_ROUTES" && NEED_WP_STOP=1
if [ "$NEED_WP_STOP" -eq 1 ]; then
    echo "Clearing pinned WirePlumber default nodes and stale $HDA_CARD_NAME routes..."
    systemctl --user stop wireplumber 2>/dev/null || true
    [ -f "$WP_DEFAULT_NODES" ] && sed -i -E '/^default\.configured\.audio\.(sink|source)/d' "$WP_DEFAULT_NODES"
    [ -f "$WP_DEFAULT_ROUTES" ] && sed -i "/^${HDA_CARD_RE}:/d" "$WP_DEFAULT_ROUTES"
fi

echo "-------------------------------------"
echo "Installation complete!"

# 7. Check if snd_hda_intel is loaded with a model= override (reboot instead of reloading)
ACTIVE_HDA_MODELS=""
if [ -r /sys/module/snd_hda_intel/parameters/model ]; then
    ACTIVE_HDA_MODELS=$(tr ',' '\n' < /sys/module/snd_hda_intel/parameters/model | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -vE '^(\(null\))?$' | paste -sd, -)
fi
if [ -n "$ACTIVE_HDA_MODELS" ]; then
    echo "----------------------------------------------------------------------"
    echo "NOTICE: snd_hda_intel is currently loaded with model=$ACTIVE_HDA_MODELS."
    echo "Remove any 'model=' option from /etc/modprobe.d/ or GRUB if present,"
    echo "then reboot to apply changes (instead of reloading snd_hda_intel)."
    echo "----------------------------------------------------------------------"
    read -rp "Reboot now? [y/N]: " do_reboot
    [[ "$do_reboot" =~ ^[Yy]$ ]] && sudo reboot && exit 0
    systemctl --user start wireplumber 2>/dev/null || true
    echo "Skipping audio service restart. Please reboot when ready."
    exit 0
fi

# 8. Restart PipeWire/WirePlumber and configure profile & volumes
echo "Restarting PipeWire and WirePlumber..."
SERVICES=(pipewire wireplumber)
systemctl --user is-active --quiet pipewire-pulse.service 2>/dev/null && SERVICES+=(pipewire-pulse)

if ! systemctl --user restart "${SERVICES[@]}"; then
    echo "Warning: Failed to restart PipeWire/WirePlumber. Run manually:"
    echo "systemctl --user restart pipewire wireplumber"
    exit 0
fi

if ! command -v wpctl >/dev/null 2>&1; then
    echo "Warning: 'wpctl' not found. Use the Volume Control app to set the profile and volumes manually."
    exit 0
fi

echo "Checking Built-in Audio ($HDA_CARD_NAME) for profile '$TARGET_PROFILE_LABEL'..."
PROFILE_INFO=""
for ((i = 0; i < 20; i++)); do
    PROFILE_INFO=$(find_profile_info "$TARGET_PROFILE" "$HDA_CARD_NAME")
    [ -n "$PROFILE_INFO" ] && break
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
    WP_DEFAULT_PROFILE="$STATE_DIR/wireplumber/default-profile"
    if [ -f "$WP_DEFAULT_PROFILE" ] && grep -Fq "$HDA_CARD_NAME=$TARGET_PROFILE" "$WP_DEFAULT_PROFILE"; then
        echo "Note: Profile '$TARGET_PROFILE_LABEL' is not currently active (headphones or optical TOSLINK plugged in), but is already saved for speaker fallback."
    else
        echo "Note: Profile '$TARGET_PROFILE_LABEL' is currently unavailable (headphones or optical TOSLINK may be plugged in)."
        echo "Unplug headphones/TOSLINK and re-run this script once so WirePlumber saves Surround 4.0 as the speaker profile."
    fi
fi

echo "Waiting for '$TARGET_SINK_NAME' and '$HW_SINK_NAME' sinks..."
SINK_ID="" HW_SINK_ID=""
for ((i = 0; i < 20; i++)); do
    SINK_ID=$(find_sink_id "$TARGET_SINK_NAME" "$TARGET_SINK_NODE")
    HW_SINK_ID=$(find_sink_id "$HW_SINK_NAME" "$HW_SINK_NODE")
    [ -n "$SINK_ID" ] && { [ -n "$HW_SINK_ID" ] || [ -z "$PROFILE_INFO" ]; } && break
    sleep 0.5
done

# Brief settle delay so WirePlumber finishes restoring hardware routes first
sleep 1
SINK_ID=$(find_sink_id "$TARGET_SINK_NAME" "$TARGET_SINK_NODE")
HW_SINK_ID=$(find_sink_id "$HW_SINK_NAME" "$HW_SINK_NODE")

if [ -n "$SINK_ID" ]; then
    set_sink_vol "$SINK_ID" "$TARGET_SINK_VOLUME" "50%" "$TARGET_SINK_NAME"
    echo "Automatic default sink switching enabled via WirePlumber priorities (no hard-pinned default sink)."
else
    echo "Warning: Timed out waiting for '$TARGET_SINK_NAME' to appear in PipeWire."
    echo "Run 'wpctl status' or 'journalctl --user -u pipewire -n 30' to check for config errors."
fi

if [ -n "$HW_SINK_ID" ]; then
    set_sink_vol "$HW_SINK_ID" "$HW_SINK_VOLUME" "100%" "$HW_SINK_NAME"
elif [ -n "$PROFILE_INFO" ]; then
    echo "Warning: Could not find '$HW_SINK_NAME' to set volume."
fi
