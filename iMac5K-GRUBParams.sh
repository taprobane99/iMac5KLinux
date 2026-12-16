#!/bin/sh
set -eu

[ "$(id -u)" -eq 0 ] || { echo "Run as root (e.g. sudo sh $0)" >&2; exit 1; }

GRUB="/etc/default/grub"
MODEL=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)

case "$MODEL" in
	iMac17,1) FLAGS="amdgpu.ppfeaturemask=0xfff7bbff pcie_ports=native" ;; # pcie_ports=native fixed in kernel 7.4
	iMac18,2) FLAGS="iommu=pt" ;;
	iMac*)    echo "No GRUB parameters required for $MODEL."; exit 0 ;;
	*)        echo "Unsupported hardware: ${MODEL:-unknown}" >&2; exit 1 ;;
esac

CURRENT=$(set +eu; . "$GRUB" >/dev/null 2>&1; printf '%s' "${GRUB_CMDLINE_LINUX_DEFAULT:-}")
NEW="$CURRENT"
for f in $FLAGS; do
	case " $NEW " in
		*" ${f%=*}="*) ;;
		*) NEW="${NEW:+$NEW }$f" ;;
	esac
done

[ "$NEW" = "$CURRENT" ] && { echo "Already configured: $NEW"; exit 0; }

cp "$GRUB" "$GRUB.bak.$(date +%Y%m%d%H%M%S)"
if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$GRUB"; then
	sed -i "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\"|" "$GRUB"
else
	printf 'GRUB_CMDLINE_LINUX_DEFAULT="%s"\n' "$NEW" >> "$GRUB"
fi

echo "Updated: GRUB_CMDLINE_LINUX_DEFAULT=\"$NEW\""
update-grub
