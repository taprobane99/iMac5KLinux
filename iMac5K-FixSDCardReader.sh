#!/bin/sh
set -eu

MODPROBE_CONF="/etc/modprobe.d/sdhci-bcm57765.conf"
UDEV_RULE="/etc/udev/rules.d/99-bcm57765-clkpm.rules"

if [ "$(id -u)" -ne 0 ]; then
	echo "Please run as root (e.g. sudo sh $0)" >&2
	exit 1
fi

if grep -q '^/dev/mmcblk' /proc/mounts; then
	echo "An SD card partition is currently mounted. Unmount/eject it first." >&2
	exit 1
fi

echo "Writing $MODPROBE_CONF..."
cat <<'EOF' > "$MODPROBE_CONF"
# Broadcom BCM57765/57785 SDXC reader: disable 1.8V UHS-I signaling (SDHCI_QUIRK2_NO_1_8_V)
options sdhci debug_quirks2=0x4
EOF

echo "Writing $UDEV_RULE..."
cat <<'EOF' > "$UDEV_RULE"
# Disable PCIe ClockPM on Broadcom BCM57766 (Ethernet) and BCM57765 (SDXC)
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x14e4", ATTR{device}=="0x1686", ATTR{link/clkpm}="0"
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x14e4", ATTR{device}=="0x16bc", ATTR{link/clkpm}="0"
EOF

echo "Reloading udev rules and disabling ClockPM..."
udevadm control --reload-rules
for dev in /sys/bus/pci/devices/*; do
	[ -r "$dev/vendor" ] && [ -r "$dev/device" ] || continue
	vend=$(cat "$dev/vendor")
	prod=$(cat "$dev/device")
	if [ "$vend" = "0x14e4" ] && { [ "$prod" = "0x1686" ] || [ "$prod" = "0x16bc" ]; }; then
		udevadm trigger --subsystem-match=pci --sysname-match="$(basename "$dev")"
		if [ -w "$dev/link/clkpm" ]; then
			echo 0 > "$dev/link/clkpm"
		fi
	fi
done

echo "Reloading sdhci and sdhci_pci modules..."
modprobe -r sdhci_pci sdhci 2>/dev/null || true
modprobe sdhci
modprobe sdhci_pci

echo "Updating initramfs..."
update-initramfs -u

echo
echo "Verification:"
printf "  sdhci debug_quirks2: %s\n" "$(cat /sys/module/sdhci/parameters/debug_quirks2)"
for dev in /sys/bus/pci/devices/*; do
	[ -r "$dev/vendor" ] && [ -r "$dev/device" ] || continue
	vend=$(cat "$dev/vendor")
	prod=$(cat "$dev/device")
	if [ "$vend" = "0x14e4" ] && { [ "$prod" = "0x1686" ] || [ "$prod" = "0x16bc" ]; }; then
		printf "  %s (%s:%s) clkpm=%s l1_aspm=%s\n" \
			"$(basename "$dev")" "$vend" "$prod" \
			"$(cat "$dev/link/clkpm" 2>/dev/null || echo n/a)" \
			"$(cat "$dev/link/l1_aspm" 2>/dev/null || echo n/a)"
	fi
done
