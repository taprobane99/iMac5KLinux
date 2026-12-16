#!/bin/sh
set -eu

if [ "$(id -u)" -eq 0 ]; then
    printf 'Run this script as your regular user, not with sudo.\n' >&2
    printf 'It will prompt for sudo only for apt-get and /usr/local/lib/ladspa.\n' >&2
    exit 1
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
LADSPA_DIR="/usr/local/lib/ladspa"
PW_CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/pipewire/pipewire.conf.d"

ADMA_SRC="$SCRIPT_DIR/adma_first_order.c"
ADMA_CONF_SRC="$SCRIPT_DIR/10-adma-beamformer.conf"
DF_PLUGIN="$LADSPA_DIR/libdeep_filter_ladspa.so"
DF_VERSION="0.5.6"

for file in "$ADMA_SRC" "$ADMA_CONF_SRC"; do
    if [ ! -f "$file" ]; then
        printf 'Error: missing required file: %s\n' "$file" >&2
        exit 1
    fi
done

# 1. Install build (and download) dependencies on Ubuntu 26.10 if missing
MISSING_PKGS=""
for pkg in gcc libc6-dev ladspa-sdk; do
    if ! dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qx 'install ok installed'; then
        MISSING_PKGS="$MISSING_PKGS $pkg"
    fi
done

if [ ! -f "$DF_PLUGIN" ] && ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    MISSING_PKGS="$MISSING_PKGS curl"
fi

if [ -n "$MISSING_PKGS" ]; then
    printf 'Installing missing packages:%s\n' "$MISSING_PKGS"
    sudo apt-get update
    # Intentional word splitting on space-separated package names
    # shellcheck disable=SC2086
    sudo apt-get install -y $MISSING_PKGS
else
    printf 'All required dependencies are already installed.\n'
fi

# 2. Compile ADMA LADSPA plugin in a temporary build directory
BUILD_DIR=$(mktemp -d)
trap 'rm -rf "$BUILD_DIR"' EXIT INT TERM

CFLAGS="-O2 -std=c99 -Wall -Wextra -shared -fPIC"

printf 'Compiling adma_first_order.so...\n'
# shellcheck disable=SC2086
gcc $CFLAGS "$ADMA_SRC" -o "$BUILD_DIR/adma_first_order.so" -lm

# 3. Install compiled ADMA plugin and DeepFilterNet LADSPA plugin (if missing)
printf 'Installing ADMA plugin to %s...\n' "$LADSPA_DIR"
sudo install -Dm755 "$BUILD_DIR/adma_first_order.so" "$LADSPA_DIR/adma_first_order.so"

if [ -f "$DF_PLUGIN" ]; then
    printf 'DeepFilterNet LADSPA plugin already installed at %s.\n' "$DF_PLUGIN"
else
    case "$(uname -m)" in
        x86_64)        DF_TARGET="x86_64-unknown-linux-gnu" ;;
        aarch64|arm64) DF_TARGET="aarch64-unknown-linux-gnu" ;;
        armv7*)        DF_TARGET="armv7-unknown-linux-gnueabihf" ;;
        *)
            printf 'Error: unsupported architecture for prebuilt DeepFilterNet LADSPA plugin: %s\n' "$(uname -m)" >&2
            exit 1
            ;;
    esac

    DF_URL="https://github.com/Rikorose/DeepFilterNet/releases/download/v${DF_VERSION}/libdeep_filter_ladspa-${DF_VERSION}-${DF_TARGET}.so"
    printf 'Downloading DeepFilterNet LADSPA plugin v%s (%s)...\n' "$DF_VERSION" "$DF_TARGET"

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL "$DF_URL" -o "$BUILD_DIR/libdeep_filter_ladspa.so"
    else
        wget -qO "$BUILD_DIR/libdeep_filter_ladspa.so" "$DF_URL"
    fi

    printf 'Installing DeepFilterNet plugin to %s...\n' "$DF_PLUGIN"
    sudo install -Dm755 "$BUILD_DIR/libdeep_filter_ladspa.so" "$DF_PLUGIN"
fi

if command -v analyseplugin >/dev/null 2>&1; then
    analyseplugin "$LADSPA_DIR/adma_first_order.so" >/dev/null
    analyseplugin "$DF_PLUGIN" >/dev/null
    printf 'Verified ADMA and DeepFilterNet LADSPA plugins with analyseplugin.\n'
fi

# 4. Install PipeWire filter-chain config from the install folder
ADMA_CONF_DST="$PW_CONF_DIR/10-adma-beamformer.conf"

printf 'Installing %s...\n' "$ADMA_CONF_DST"
install -Dm644 "$ADMA_CONF_SRC" "$ADMA_CONF_DST"

# 5. Reload PipeWire if running in the current user session
if command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet pipewire.service; then
    printf 'Restarting PipeWire...\n'
    systemctl --user restart pipewire.service
    printf 'Done. Active config: %s\n' "$ADMA_CONF_DST"
else
    printf 'Installed config, but PipeWire user service was not active in this shell.\n'
    printf 'Run "systemctl --user restart pipewire.service" in your desktop session.\n'
fi
