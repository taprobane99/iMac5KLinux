#!/usr/bin/env bash
# Self-contained installer for the "Mac Speakers" PipeWire LR4 crossover config
# Target hardware: 2017 15-inch MacBook Pro (MacBookPro14,3 / A1707)
#   - 4 discrete speakers: 2 micro-tweeters + 2 mid-bass woofers
#   - Cirrus Logic CS8409 + 4x MAX98706 amplifiers (snd_hda_macbookpro driver)
#
# Crossover design:
#   - 4th-order Linkwitz-Riley (LR4, 24 dB/octave) at 2000 Hz (configurable)
#   - Built purely from PipeWire builtin biquads (no LV2/LADSPA plugins needed)
#   - Two cascaded 2nd-order Butterworth stages per band ("Q" = 0.0 dB resonance
#     in PipeWire's bq_lowpass/bq_highpass = exact Q=1/sqrt(2) Butterworth;
#     cascading two gives -6.02 dB at fc, in-phase, 0.00 dB flat sum)

set -euo pipefail

CONFIG_NAME="Mac Speakers.conf"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/pipewire/pipewire.conf.d"
CONFIG_PATH="${CONFIG_DIR}/${CONFIG_NAME}"
DEFAULT_TARGET="alsa_output.pci-0000_00_1f.3.analog-surround-40"

CROSSOVER_HZ="2000.0"
LAYOUT="tw-wf"
TARGET_SINK=""
DO_RESTART=1
DO_PROFILE=1
UNINSTALL=0

usage() {
    cat <<'EOF'
Usage: ./install-mac-speakers.sh [OPTIONS]

Installs the "Mac Speakers" PipeWire LR4 crossover configuration for a
2017 15-inch MacBook Pro (2 tweeters + 2 woofers) into:
  ${XDG_CONFIG_HOME:-$HOME/.config}/pipewire/pipewire.conf.d/Mac Speakers.conf
Any other *.conf files in that directory are renamed to *.conf.disabled.

Options:
  --freq <Hz>          Crossover frequency in Hz (default: 2000.0, range: 100-15000)
  --layout <mode>      4-channel speaker mapping on [ FL FR RL RR ]:
                         tw-wf  FL=LT, FR=RT, RL=LW, RR=RW (default, snd_hda_macbookpro)
                         wf-tw  FL=LW, FR=RW, RL=LT, RR=RT (if tweeters/woofers swapped)
                         apple  FL=LT, FR=LW, RL=RT, RR=RW (unpatched L-L-R-R TDM order)
  --target <sink>      Explicit 4-channel ALSA sink name for target.object
                       (default: auto-detect, fallback to CS8409 PCI 00:1f.3 4.0 sink)
  --no-profile-switch  Do not switch the audio card to a 4.0 Surround profile
  --no-restart         Install config without restarting PipeWire services
  --uninstall          Remove "Mac Speakers.conf" and restart PipeWire
  -h, --help           Show this help message
EOF
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '==> %s\n' "$*"
}

warn() {
    printf 'Warning: %s\n' "$*" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --freq)
            [[ $# -ge 2 ]] || die "--freq requires a value in Hz"
            CROSSOVER_HZ="$2"
            shift 2
            ;;
        --layout)
            [[ $# -ge 2 ]] || die "--layout requires one of: tw-wf, wf-tw, apple"
            LAYOUT="$2"
            shift 2
            ;;
        --target)
            [[ $# -ge 2 ]] || die "--target requires a PipeWire/ALSA sink name"
            TARGET_SINK="$2"
            shift 2
            ;;
        --no-profile-switch)
            DO_PROFILE=0
            shift
            ;;
        --no-restart)
            DO_RESTART=0
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1 (use --help for usage)"
            ;;
    esac
done

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    die "Do not run this script with sudo/root. PipeWire runs as a user service; run as your normal desktop user."
fi

# Validate and normalize crossover frequency (e.g. 2000 -> 2000.0)
CROSSOVER_HZ="$(awk -v v="$CROSSOVER_HZ" '
BEGIN {
    if (v !~ /^[0-9]+(\.[0-9]+)?$/) exit 1;
    val = v + 0;
    if (val < 100 || val > 15000) exit 1;
    if (val == int(val)) printf "%.1f", val;
    else printf "%g", val;
}')" || die "Invalid --freq value '${CROSSOVER_HZ}'. Provide a number between 100 and 15000 Hz."

case "$LAYOUT" in
    tw-wf)
        OUTPUTS_LINE='outputs = [ "hp_l2:Out" "hp_r2:Out" "lp_l2:Out" "lp_r2:Out" ]'
        LAYOUT_DESC="FL=Left Tweeter, FR=Right Tweeter, RL=Left Woofer, RR=Right Woofer"
        ;;
    wf-tw)
        OUTPUTS_LINE='outputs = [ "lp_l2:Out" "lp_r2:Out" "hp_l2:Out" "hp_r2:Out" ]'
        LAYOUT_DESC="FL=Left Woofer, FR=Right Woofer, RL=Left Tweeter, RR=Right Tweeter"
        ;;
    apple)
        OUTPUTS_LINE='outputs = [ "hp_l2:Out" "lp_l2:Out" "hp_r2:Out" "lp_r2:Out" ]'
        LAYOUT_DESC="FL=Left Tweeter, FR=Left Woofer, RL=Right Tweeter, RR=Right Woofer"
        ;;
    *)
        die "Invalid --layout '${LAYOUT}'. Expected one of: tw-wf, wf-tw, apple"
        ;;
esac

restart_pipewire() {
    if [[ "$DO_RESTART" -eq 0 ]]; then
        info "Skipping PipeWire restart (--no-restart)."
        return 0
    fi

    if ! command -v systemctl >/dev/null 2>&1; then
        warn "systemctl not found; please restart PipeWire manually."
        return 0
    fi

    local units=()
    local u
    for u in pipewire.service pipewire-pulse.service wireplumber.service pipewire-media-session.service; do
        if systemctl --user is-active --quiet "$u" 2>/dev/null; then
            units+=("$u")
        fi
    done

    if [[ "${#units[@]}" -eq 0 ]]; then
        warn "No active PipeWire user services detected in this session. Restart PipeWire manually on your MacBook Pro:"
        printf '    systemctl --user restart pipewire pipewire-pulse wireplumber\n'
        return 0
    fi

    info "Restarting PipeWire user services: ${units[*]}"
    systemctl --user restart "${units[@]}"
}

if [[ "$UNINSTALL" -eq 1 ]]; then
    if [[ -f "$CONFIG_PATH" ]]; then
        rm -f "$CONFIG_PATH"
        info "Removed: $CONFIG_PATH"
    else
        info "Config not found (already uninstalled): $CONFIG_PATH"
    fi
    restart_pipewire
    exit 0
fi

# Reject characters that would break SPA-JSON string quoting in target.object
if [[ -n "$TARGET_SINK" && "$TARGET_SINK" =~ [\"\\[:cntrl:]] ]]; then
    die "Invalid characters in --target sink name."
fi

detect_4ch_sink() {
    local sink=""
    if command -v pactl >/dev/null 2>&1 && pactl info >/dev/null 2>&1; then
        # Prefer an existing 4.0 analog surround sink (CS8409 on 00:1f.3 first)
        sink="$(pactl list short sinks 2>/dev/null | awk '$2 ~ /^alsa_output\.pci-0000_00_1f\.3\.analog-surround-40$/ { print $2; exit }')"
        if [[ -z "$sink" ]]; then
            sink="$(pactl list short sinks 2>/dev/null | awk '$2 ~ /^alsa_output\.pci-.*\.analog-surround-40$/ { print $2; exit }')"
        fi

        # If not active yet, try switching the built-in PCI audio card to a 4.0 Surround profile
        if [[ -z "$sink" && "$DO_PROFILE" -eq 1 ]]; then
            local card=""
            local profile=""
            card="$(pactl list short cards 2>/dev/null | awk '$2 ~ /^alsa_card\.pci-0000_00_1f\.3$/ { print $2; exit }')"
            if [[ -z "$card" ]]; then
                card="$(pactl list short cards 2>/dev/null | awk '$2 ~ /^alsa_card\.pci-/ { print $2; exit }')"
            fi
            if [[ -n "$card" ]]; then
                profile="$(pactl list cards 2>/dev/null | awk -v target="$card" '
                    $0 ~ "Name: " target "$" { in_card=1; next }
                    in_card && /^Card #/ { in_card=0 }
                    in_card && /^\tProfiles:/ { in_prof=1; next }
                    in_card && in_prof && /^\t[A-Za-z]/ { in_prof=0 }
                    in_card && in_prof {
                        sub(/^\t\t/, "")
                        split($0, a, ": ")
                        if (a[1] == "output:analog-surround-40+input:analog-stereo") { best = a[1]; exit }
                        if (a[1] == "output:analog-surround-40" && best == "") { best = a[1] }
                    }
                    END { if (best != "") print best }
                ')"
                if [[ -n "$profile" ]]; then
                    info "Switching ${card} to 4-channel profile: ${profile}"
                    if pactl set-card-profile "$card" "$profile" 2>/dev/null; then
                        sleep 1
                        sink="$(pactl list short sinks 2>/dev/null | awk '$2 ~ /^alsa_output\.pci-.*\.analog-surround-40$/ { print $2; exit }')"
                    else
                        warn "Could not switch card profile automatically."
                    fi
                fi
            fi
        fi
    fi
    printf '%s' "$sink"
}

if [[ -z "$TARGET_SINK" ]]; then
    TARGET_SINK="$(detect_4ch_sink || true)"
    if [[ -n "$TARGET_SINK" ]]; then
        info "Detected 4-channel speaker sink: ${TARGET_SINK}"
    else
        TARGET_SINK="$DEFAULT_TARGET"
        warn "Could not auto-detect a 4.0 Surround ALSA sink; using default: ${TARGET_SINK}"
        warn "Ensure your MacBook Pro built-in audio profile is set to 'Analog Surround 4.0 Output' (e.g. in pavucontrol)."
    fi
fi

mkdir -p "$CONFIG_DIR"

TMP_FILE="$(mktemp "${CONFIG_DIR}/.mac-speakers.XXXXXX")"
trap 'rm -f "$TMP_FILE"' EXIT

cat > "$TMP_FILE" <<EOF
# Mac Speakers - Simple 4th-Order Linkwitz-Riley (LR4) Crossover
# Target: 2017 15-inch MacBook Pro (MacBookPro14,3 / A1707)
#         Cirrus Logic CS8409 + 4x MAX98706 amps (2 tweeters, 2 woofers)
#
# Crossover frequency: ${CROSSOVER_HZ} Hz, LR4 (24 dB/octave)
# Note on PipeWire biquads:
#   PipeWire's builtin bq_lowpass and bq_highpass interpret "Q" as resonance
#   in dB (0.0 dB = Butterworth Q = 1/sqrt(2)). Cascading two identical
#   Butterworth stages per band yields a phase-aligned LR4 crossover (-6 dB at
#   ${CROSSOVER_HZ} Hz on both bands, 0 dB flat sum with normal polarity).
#
# Channel layout (${LAYOUT}): ${LAYOUT_DESC}

context.modules = [
    { name = libpipewire-module-filter-chain
        args = {
            node.description = "Mac Speakers"
            media.name       = "Mac Speakers"
            filter.graph = {
                nodes = [
                    # Split stereo input so each channel feeds both LP and HP chains
                    { type = builtin name = in_l  label = copy }
                    { type = builtin name = in_r  label = copy }

                    # Left Tweeter: LR4 High-Pass (2x cascaded 2nd-order Butterworth)
                    { type = builtin name = hp_l1 label = bq_highpass control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }
                    { type = builtin name = hp_l2 label = bq_highpass control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }

                    # Right Tweeter: LR4 High-Pass
                    { type = builtin name = hp_r1 label = bq_highpass control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }
                    { type = builtin name = hp_r2 label = bq_highpass control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }

                    # Left Woofer: LR4 Low-Pass (2x cascaded 2nd-order Butterworth)
                    { type = builtin name = lp_l1 label = bq_lowpass  control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }
                    { type = builtin name = lp_l2 label = bq_lowpass  control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }

                    # Right Woofer: LR4 Low-Pass
                    { type = builtin name = lp_r1 label = bq_lowpass  control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }
                    { type = builtin name = lp_r2 label = bq_lowpass  control = { "Freq" = ${CROSSOVER_HZ} "Q" = 0.0 } }
                ]
                links = [
                    { output = "in_l:Out"  input = "hp_l1:In" }
                    { output = "hp_l1:Out" input = "hp_l2:In" }
                    { output = "in_r:Out"  input = "hp_r1:In" }
                    { output = "hp_r1:Out" input = "hp_r2:In" }

                    { output = "in_l:Out"  input = "lp_l1:In" }
                    { output = "lp_l1:Out" input = "lp_l2:In" }
                    { output = "in_r:Out"  input = "lp_r1:In" }
                    { output = "lp_r1:Out" input = "lp_r2:In" }
                ]
                inputs  = [ "in_l:In" "in_r:In" ]
                # Output order matches playback.props audio.position = [ FL FR RL RR ]
                # If tweeters & woofers sound inverted, re-run installer with --layout wf-tw
                ${OUTPUTS_LINE}
            }
            capture.props = {
                node.name        = "mac_speakers"
                node.description = "Mac Speakers"
                media.class      = "Audio/Sink"
                audio.channels   = 2
                audio.position   = [ FL FR ]
            }
            playback.props = {
                node.name         = "mac_speakers_out"
                node.description  = "Mac Speakers Out"
                node.passive      = true
                audio.channels    = 4
                audio.position    = [ FL FR RL RR ]
                stream.dont-remix = true
                target.object     = "${TARGET_SINK}"
            }
        }
    }
]
EOF

if command -v spa-json-dump >/dev/null 2>&1; then
    spa-json-dump "$TMP_FILE" >/dev/null || die "Generated PipeWire config failed spa-json-dump syntax check."
fi

# Disable any other *.conf files in pipewire.conf.d so they don't conflict
shopt -s nullglob
for existing_conf in "${CONFIG_DIR}"/*.conf; do
    if [[ "$(basename "$existing_conf")" == "$CONFIG_NAME" ]]; then
        continue
    fi
    mv -f -- "$existing_conf" "${existing_conf}.disabled"
    info "Disabled existing config: $(basename "$existing_conf") -> $(basename "$existing_conf").disabled"
done
shopt -u nullglob

if [[ -f "$CONFIG_PATH" ]] && ! cmp -s "$TMP_FILE" "$CONFIG_PATH"; then
    cp -p "$CONFIG_PATH" "${CONFIG_PATH}.bak"
    info "Backed up existing config to: ${CONFIG_PATH}.bak"
fi

chmod 0644 "$TMP_FILE"
mv -f "$TMP_FILE" "$CONFIG_PATH"
trap - EXIT

info "Installed: ${CONFIG_PATH}"
printf '    Crossover : %s Hz LR4 (24 dB/octave)\n' "$CROSSOVER_HZ"
printf '    Layout    : %s (%s)\n' "$LAYOUT" "$LAYOUT_DESC"
printf '    Target    : %s\n' "$TARGET_SINK"

restart_pipewire

cat <<EOF

Next steps:
  1. Select "Mac Speakers" as your default output in Sound Settings
     (or run: pactl set-default-sink mac_speakers).
  2. Keep the underlying 4.0 hardware sink at 100% and control volume on
     "Mac Speakers" (start at ~25% volume when first testing).
  3. Verify tweeter vs. woofer routing at low volume:
       - High frequencies should come from the top grilles beside the keyboard.
       - Bass/low-mids should come from the woofer chambers.
     If highs and lows are swapped on your driver revision, re-run with:
       ./install-mac-speakers.sh --layout wf-tw
     To uninstall at any time:
       ./install-mac-speakers.sh --uninstall
EOF

