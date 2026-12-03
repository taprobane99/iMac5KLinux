#!/bin/sh
set -eu

# Configures user-level apps on Ubuntu 26.10 to offload video decoding to the
# headless Intel HD 630 (PCI 00:02.0) while amdgpu drives the display, and
# installs igt-gpu-tools (via sudo) if not already installed.
# Run as your normal user (do NOT use sudo).

# --- User-tunable toggles (match what worked during your test) ---
VULKAN_DIRECT_EXPORT="false"   # Set to "true" if zero-copy direct-export worked for you
DISABLE_RDD_SANDBOX="0"        # Set to "1" only if you needed MOZ_DISABLE_RDD_SANDBOX=1
DISABLE_AV1="true"             # Set to "false" if you want software AV1 instead of HW VP9
DISABLE_VAAPI="true"           # Keeps Firefox on Vulkan Video rather than VA-API

INTEL_PCI_ID="8086:5912"
INTEL_BY_PATH="/dev/dri/by-path/pci-0000:00:02.0-render"

BIN_DIR="$HOME/.local/bin"
APP_DIR="$HOME/.local/share/applications"
FF_WRAPPER="$BIN_DIR/firefox-intel-vulkan"
MPV_WRAPPER="$BIN_DIR/mpv-intel-vaapi"

JS_BEGIN="// BEGIN imac-igpu-apps"
JS_END="// END imac-igpu-apps"
CONF_BEGIN="# BEGIN imac-igpu-apps"
CONF_END="# END imac-igpu-apps"

TMP_FILE=""
cleanup() {
    rm -f "$TMP_FILE"
}
trap cleanup EXIT HUP INT TERM

die() {
    printf 'Error: %s\n' "$1" >&2
    exit 1
}

[ "$(id -u)" -ne 0 ] || die "Run this script as your normal user, not with sudo."

if [ ! -e "$INTEL_BY_PATH" ]; then
    printf 'Warning: %s not found right now (continuing setup anyway).\n' "$INTEL_BY_PATH" >&2
fi

# Locate real Firefox binary (avoid any wrapper in ~/.local/bin)
FF_BIN=""
for candidate in /usr/bin/firefox /snap/bin/firefox /usr/local/bin/firefox; do
    if [ -x "$candidate" ]; then
        FF_BIN="$candidate"
        break
    fi
done
[ -n "$FF_BIN" ] || FF_BIN=$(command -v firefox 2>/dev/null || true)
[ -n "$FF_BIN" ] || die "Could not locate Firefox binary."

mkdir -p "$BIN_DIR" "$APP_DIR"

# 1. Install Firefox Intel Vulkan Video wrapper
printf '[1/5] Writing Firefox wrapper to %s...\n' "$FF_WRAPPER"
cat <<EOF > "$FF_WRAPPER"
#!/bin/sh
INTEL_NODE=\$(readlink -f "$INTEL_BY_PATH" 2>/dev/null || true)

if [ -n "\$INTEL_NODE" ] && [ -c "\$INTEL_NODE" ]; then
    export MOZ_DRM_DEVICE="\$INTEL_NODE"
fi

export MOZ_ENABLE_WAYLAND=1
export ANV_DEBUG=video-decode
export MESA_VK_DEVICE_SELECT="$INTEL_PCI_ID"
export MESA_VK_DEVICE_SELECT_FORCE_DEFAULT_DEVICE=1
EOF

if [ "$DISABLE_RDD_SANDBOX" = "1" ]; then
    cat <<'EOF' >> "$FF_WRAPPER"
export MOZ_DISABLE_RDD_SANDBOX=1
EOF
fi

cat <<EOF >> "$FF_WRAPPER"

exec "$FF_BIN" "\$@"
EOF
chmod 0755 "$FF_WRAPPER"

# 2. Write managed Firefox user.js block into every existing profile
printf '[2/5] Applying Firefox preferences to profile user.js...\n'
XDG_CFG="${XDG_CONFIG_HOME:-$HOME/.config}"
PROFILE_COUNT=0

for base in \
    "$XDG_CFG/mozilla/firefox" \
    "$HOME/.mozilla/firefox" \
    "$HOME/snap/firefox/common/.config/mozilla/firefox" \
    "$HOME/snap/firefox/common/.mozilla/firefox"
do
    [ -f "$base/profiles.ini" ] || continue

    PROF_PATHS=$(awk -v base="$base" '
        /^\[/ {
            if (path != "") print (is_rel == "0" ? path : base "/" path)
            path = ""; is_rel = "1"; next
        }
        /^IsRelative=/ { is_rel = substr($0, 12); next }
        /^Path=/       { path = substr($0, 6); next }
        END {
            if (path != "") print (is_rel == "0" ? path : base "/" path)
        }
    ' "$base/profiles.ini")

    OLD_IFS=$IFS
    IFS='
'
    for prof_dir in $PROF_PATHS; do
        [ -d "$prof_dir" ] || continue
        user_js="$prof_dir/user.js"
        TMP_FILE=$(mktemp "$prof_dir/user.js.XXXXXX")
        if [ -f "$user_js" ]; then
            awk -v begin="$JS_BEGIN" -v end="$JS_END" '
                BEGIN { skip = 0 }
                $0 == begin { skip = 1; next }
                $0 == end   { skip = 0; next }
                !skip       { print }
            ' "$user_js" > "$TMP_FILE"
        fi

        cat <<EOF >> "$TMP_FILE"
$JS_BEGIN
user_pref("gfx.webrender.all", true);
user_pref("media.hardware-video-decoding.force-enabled", true);
user_pref("media.hardware-video-decoding-vulkan.enabled", true);
user_pref("media.hardware-video-decoding-vulkan.force-enabled", true);
user_pref("media.hardware-video-decoding-vulkan.direct-export.enabled", $VULKAN_DIRECT_EXPORT);
user_pref("media.ffmpeg.vaapi.enabled", $( [ "$DISABLE_VAAPI" = "true" ] && printf 'false' || printf 'true' ));
user_pref("media.av1.enabled", $( [ "$DISABLE_AV1" = "true" ] && printf 'false' || printf 'true' ));
$JS_END
EOF
        mv "$TMP_FILE" "$user_js"
        TMP_FILE=""
        printf '      Updated %s\n' "$user_js"
        PROFILE_COUNT=$((PROFILE_COUNT + 1))
    done
    IFS=$OLD_IFS
done

if [ "$PROFILE_COUNT" -eq 0 ]; then
    printf '      Warning: No Firefox profiles found yet. Launch Firefox once, then re-run.\n' >&2
fi

# 3. Override Firefox .desktop launcher(s) for Ubuntu Dock / GNOME Shell
printf '[3/5] Creating Ubuntu Dock desktop override(s) in %s...\n' "$APP_DIR"
DESKTOP_COUNT=0

for src_desktop in \
    /usr/share/applications/firefox.desktop \
    /var/lib/snapd/desktop/applications/firefox_firefox.desktop
do
    [ -f "$src_desktop" ] || continue
    dst_desktop="$APP_DIR/$(basename -- "$src_desktop")"
    TMP_FILE=$(mktemp "$APP_DIR/firefox.desktop.XXXXXX")

    awk -v wrapper="$FF_WRAPPER" '
        /^DBusActivatable=/ {
            print "DBusActivatable=false"
            next
        }
        /^Icon=\/snap\/firefox\/[0-9]+\// {
            sub(/^Icon=\/snap\/firefox\/[0-9]+\//, "Icon=/snap/firefox/current/")
        }
        /^Exec=/ {
            cmd = substr($0, 6)
            args = ""
            if (match(cmd, /(^|[ \t])([^ \t]*\/)?firefox([ \t]+|$)/)) {
                args = substr(cmd, RSTART + RLENGTH)
                sub(/^[ \t]+/, "", args)
            }
            print "Exec=" wrapper (args != "" ? " " args : "")
            next
        }
        { print }
    ' "$src_desktop" > "$TMP_FILE"

    chmod 0644 "$TMP_FILE"
    mv "$TMP_FILE" "$dst_desktop"
    TMP_FILE=""
    printf '      Installed override %s -> %s\n' "$src_desktop" "$dst_desktop"
    DESKTOP_COUNT=$((DESKTOP_COUNT + 1))
done

[ "$DESKTOP_COUNT" -gt 0 ] || die "No system Firefox .desktop file found to override."

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APP_DIR" 2>/dev/null || true
fi

# 4. Configure mpv for Intel HD 630 vaapi-copy (if mpv is installed)
if command -v mpv >/dev/null 2>&1; then
    printf '[4/5] Configuring mpv for Intel HD 630 VA-API...\n'
    MPV_DIR="$XDG_CFG/mpv"
    MPV_CONF="$MPV_DIR/mpv.conf"
    mkdir -p "$MPV_DIR"

    TMP_FILE=$(mktemp "$MPV_DIR/mpv.conf.XXXXXX")
    if [ -f "$MPV_CONF" ]; then
        awk -v begin="$CONF_BEGIN" -v end="$CONF_END" '
            BEGIN { skip = 0 }
            $0 == begin { skip = 1; next }
            $0 == end   { skip = 0; next }
            !skip       { print }
        ' "$MPV_CONF" > "$TMP_FILE"
    fi

    cat <<EOF >> "$TMP_FILE"
$CONF_BEGIN
vo=gpu-next
hwdec=vaapi-copy
vaapi-device=$INTEL_BY_PATH
$CONF_END
EOF
    mv "$TMP_FILE" "$MPV_CONF"
    TMP_FILE=""

    cat <<'EOF' > "$MPV_WRAPPER"
#!/bin/sh
exec env LIBVA_DRIVER_NAME=iHD mpv "$@"
EOF
    chmod 0755 "$MPV_WRAPPER"
    printf '      Updated %s and %s\n' "$MPV_CONF" "$MPV_WRAPPER"
else
    printf '[4/5] mpv not installed (skipped)\n'
fi

# 5. Install igt-gpu-tools if not already installed
if dpkg-query -W -f='${Status}\n' igt-gpu-tools 2>/dev/null | grep -Fq 'install ok installed'; then
    printf '[5/5] igt-gpu-tools is already installed (skipped)\n'
else
    printf '[5/5] Installing igt-gpu-tools via sudo apt-get...\n'
    command -v sudo >/dev/null 2>&1 || die "sudo is required to install igt-gpu-tools."
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y igt-gpu-tools
fi

printf '\nDone. Quit all Firefox windows completely, then click the Firefox icon in the Ubuntu Dock.\n'
printf 'Monitor Intel HD 630 decode activity with:\n'
printf '  sudo intel_gpu_top -d pci:slot=0000:00:02.0\n'
