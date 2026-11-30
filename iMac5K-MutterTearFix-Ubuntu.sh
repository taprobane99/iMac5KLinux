#!/bin/bash
# Exit immediately if a command exits with a non-zero status
set -e

echo "=== Starting Mutter Tear Fix Installation ==="

echo "-> Enabling source repositories (deb-src) in ubuntu.sources..."
# Safely changes 'Types: deb' to 'Types: deb deb-src' if it hasn't been done already
sudo sed -i 's/^Types: deb$/Types: deb deb-src/g' /etc/apt/sources.list.d/ubuntu.sources

echo "-> Updating package lists..."
sudo apt update

echo "-> Installing all build dependencies..."
sudo apt build-dep -y mutter
# Grabbing the core compiler tools and libxml2-utils for the xmllint warning
sudo apt install -y git meson ninja-build pkg-config libxml2-utils

# Detect GNOME version
GNOME_VERSION=$(gnome-shell --version | awk '{print $3}' | cut -d. -f1)
echo "-> Detected GNOME major version: $GNOME_VERSION"

if [ "$GNOME_VERSION" = "51" ]; then
    MUTTER_BRANCH="tiletear-v2-main-review"
else
    MUTTER_BRANCH="tiletear-v2-50.1-rubin"
fi

echo "-> Cloning Mutter repository (branch: $MUTTER_BRANCH)..."
rm -rf mutter-tiletear
git clone -b $MUTTER_BRANCH https://gitlab.gnome.org/adlr/mutter.git mutter-tiletear
cd mutter-tiletear

echo "-> Configuring build environment..."
meson setup build --prefix=/usr --libdir=/usr/lib/x86_64-linux-gnu --buildtype=release

echo "-> Compiling Mutter..."
ninja -C build

echo "-> Installing Mutter system-wide..."
sudo ninja -C build install

echo "-> Enabling TILE_EN=1 system-wide in /etc/environment.d/99-mutter-tile.conf..."
sudo mkdir -p /etc/environment.d
echo 'TILE_EN=1' | sudo tee /etc/environment.d/99-mutter-tile.conf

echo "=== Installation Complete ==="
echo "Please reboot your system to load the experimental compositor."
