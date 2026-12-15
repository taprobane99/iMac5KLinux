#!/bin/sh
set -eu

TARGET="/usr/local/sbin/imac-tb-recover.sh"

if [ "$(id -u)" -ne 0 ]; then
	echo "Please run as root (e.g. sudo sh $0)" >&2
	exit 1
fi

mkdir -p /usr/local/sbin

echo "Writing $TARGET..."
cat <<'EOF' > "$TARGET"
#!/bin/sh
set -eu

sleep 1
set -- /sys/bus/thunderbolt/devices/0-[1-9]*
[ -e "$1" ] && exit 0

wake_fr() {
	for d in 0000:00:1c.4 0000:05:00.0 0000:06:00.0; do
		[ -w "/sys/bus/pci/devices/$d/power/control" ] && echo on > "/sys/bus/pci/devices/$d/power/control"
	done
}

modprobe acpi_call
wake_fr
sleep 0.2
modprobe -r thunderbolt || true
wake_fr
sleep 0.2

printf '%s\n' '\_SB.PCI0.RP05.UPSB.LSTX 0 1' > /proc/acpi/call
printf '%s\n' '\_SB.PCI0.RP05.UPSB.LSTX 1 1' > /proc/acpi/call
echo 1 > /sys/bus/pci/devices/0000:05:00.0/remove
sleep 0.5
printf '%s\n' '\_SB.PCI0.RP05.UPSB.DSB0.NHI0.TRPE 0 0' > /proc/acpi/call
sleep 2
printf '%s\n' '\_SB.PCI0.RP05.UPSB.DSB0.NHI0.TRPE 1 0x64' > /proc/acpi/call
sleep 1

echo 1 > /sys/bus/pci/rescan
sleep 0.5
modprobe thunderbolt
EOF

chmod 0755 "$TARGET"

echo "Reloading systemd..."
systemctl daemon-reload

echo
echo "Verification:"
ls -l "$TARGET"
if modinfo acpi_call >/dev/null 2>&1; then
	echo "  acpi_call module: found"
else
	echo "  acpi_call module: NOT found (install acpi-call-dkms for your running kernel)" >&2
fi
