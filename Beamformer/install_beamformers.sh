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
SS1_SRC="$SCRIPT_DIR/dma_ss1.c"
ADMA_CONF_SRC="$SCRIPT_DIR/10-adma-beamformer.conf"
SS1_CONF_SRC="$SCRIPT_DIR/11-dma-ss1-beamformer.conf"

for file in "$ADMA_SRC" "$SS1_SRC" "$ADMA_CONF_SRC" "$SS1_CONF_SRC"; do
    if [ ! -f "$file" ]; then
        printf 'Error: missing required file: %s\n' "$file" >&2
        exit 1
    fi
done

# 1. Install build dependencies on Ubuntu 26.10 if missing
MISSING_PKGS=""
for pkg in gcc libc6-dev ladspa-sdk; do
    if ! dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -qx 'install ok installed'; then
        MISSING_PKGS="$MISSING_PKGS $pkg"
    fi
done

if [ -n "$MISSING_PKGS" ]; then
    printf 'Installing missing packages:%s\n' "$MISSING_PKGS"
    sudo apt-get update
    # Intentional word splitting on space-separated package names
    # shellcheck disable=SC2086
    sudo apt-get install -y $MISSING_PKGS
else
    printf 'All required build dependencies are already installed.\n'
fi

# 2. Compile both LADSPA plugins in a temporary build directory
BUILD_DIR=$(mktemp -d)
trap 'rm -rf "$BUILD_DIR"' EXIT INT TERM

CFLAGS="-O2 -std=c99 -Wall -Wextra -shared -fPIC"

printf 'Compiling adma_first_order.so...\n'
# shellcheck disable=SC2086
gcc $CFLAGS "$ADMA_SRC" -o "$BUILD_DIR/adma_first_order.so" -lm

printf 'Compiling dma_ss1.so...\n'
# shellcheck disable=SC2086
gcc $CFLAGS "$SS1_SRC" -o "$BUILD_DIR/dma_ss1.so" -lm

# 3. Install compiled plugins
printf 'Installing plugins to %s...\n' "$LADSPA_DIR"
sudo install -Dm755 "$BUILD_DIR/adma_first_order.so" "$LADSPA_DIR/adma_first_order.so"
sudo install -Dm755 "$BUILD_DIR/dma_ss1.so" "$LADSPA_DIR/dma_ss1.so"

if command -v analyseplugin >/dev/null 2>&1; then
    analyseplugin "$LADSPA_DIR/adma_first_order.so" >/dev/null
    analyseplugin "$LADSPA_DIR/dma_ss1.so" >/dev/null
    printf 'Verified both LADSPA plugins with analyseplugin.\n'
fi

# 4. Install PipeWire filter-chain configs from the install folder
ADMA_CONF_DST="$PW_CONF_DIR/10-adma-beamformer.conf"
SS1_CONF_DST="$PW_CONF_DIR/11-dma-ss1-beamformer.conf"
SS1_CONF_DISABLED="$PW_CONF_DIR/11-dma-ss1-beamformer.conf.disabled"

printf 'Installing %s...\n' "$ADMA_CONF_DST"
install -Dm644 "$ADMA_CONF_SRC" "$ADMA_CONF_DST"

printf 'Installing %s and renaming to %s...\n' "$SS1_CONF_DST" "$SS1_CONF_DISABLED"
install -Dm644 "$SS1_CONF_SRC" "$SS1_CONF_DST"
mv -f "$SS1_CONF_DST" "$SS1_CONF_DISABLED"

# 5. Reload PipeWire if running in the current user session
if command -v systemctl >/dev/null 2>&1 && systemctl --user is-active --quiet pipewire.service; then
    printf 'Restarting PipeWire...\n'
    systemctl --user restart pipewire.service
    printf 'Done. Active config: %s\n' "$ADMA_CONF_DST"
    printf 'Disabled config:     %s\n' "$SS1_CONF_DISABLED"
else
    printf 'Installed configs, but PipeWire user service was not active in this shell.\n'
    printf 'Run "systemctl --user restart pipewire.service" in your desktop session.\n'
fi
