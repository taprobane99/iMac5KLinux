#!/bin/sh
set -eu

SCRIPT="/usr/local/sbin/imac-tb-recover.sh"
SERVICE="/etc/systemd/system/imac-tb-recover.service"

if [ "$(id -u)" -ne 0 ]; then
	echo "Please run as root (e.g. sudo sh $0)" >&2
	exit 1
fi

mkdir -p /usr/local/sbin

cat <<'EOF' > "$SCRIPT"
#!/bin/sh
set -eu

has_dock() {
	set -- /sys/bus/thunderbolt/devices/0-[1-9]*
	[ -e "$1" ]
}

wake_fr() {
	for d in 0000:00:1c.4 0000:05:00.0 0000:06:00.0; do
		if [ -w "/sys/bus/pci/devices/$d/power/control" ]; then
			echo on > "/sys/bus/pci/devices/$d/power/control"
		fi
	done
}

sleep 1
has_dock && exit 0

modprobe acpi_call

for attempt in 1 2 3; do
	wake_fr
	sleep 0.2
	modprobe -r thunderbolt || true
	wake_fr
	sleep 0.2

	printf '%s\n' '\_SB.PCI0.RP05.UPSB.LSTX 0 1' > /proc/acpi/call
	printf '%s\n' '\_SB.PCI0.RP05.UPSB.LSTX 1 1' > /proc/acpi/call
	if [ -w /sys/bus/pci/devices/0000:05:00.0/remove ]; then
		echo 1 > /sys/bus/pci/devices/0000:05:00.0/remove
	fi
	sleep 0.5
	printf '%s\n' '\_SB.PCI0.RP05.UPSB.DSB0.NHI0.TRPE 0 0' > /proc/acpi/call
	sleep 2
	printf '%s\n' '\_SB.PCI0.RP05.UPSB.DSB0.NHI0.TRPE 1 0x64' > /proc/acpi/call
	sleep 2

	echo 1 > /sys/bus/pci/rescan
	modprobe thunderbolt

	for _ in 1 2 3 4 5; do
		if has_dock; then
			echo "Thunderbolt dock recovered on attempt $attempt."
			exit 0
		fi
		sleep 0.5
	done

	echo "Attempt $attempt failed; retrying..." >&2
done

echo "Thunderbolt dock did not appear after 3 attempts." >&2
exit 1
EOF
chmod 0755 "$SCRIPT"

cat <<'EOF' > "$SERVICE"
[Unit]
Description=Recover Falcon Ridge Thunderbolt link via ACPI LSTX/TRPE
After=bolt.service
Wants=bolt.service
ConditionPathExistsGlob=!/sys/bus/thunderbolt/devices/0-[1-9]*

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/imac-tb-recover.sh

[Install]
WantedBy=multi-user.target
EOF
chmod 0644 "$SERVICE"

systemctl daemon-reload
systemctl enable imac-tb-recover.service
