#!/usr/bin/env bash
set -euo pipefail

CCODE="${1:-}"
TRACE_SECONDS="${TRACE_SECONDS:-60}"
NET_WAIT_SECONDS="${NET_WAIT_SECONDS:-30}"
EVENTS_FILE="$HOME/events.txt"
INPUT_LOG="/tmp/vfiotrace.log"
REPO_DIR="$HOME/macbookpro14-3"
BIN_DIR="$REPO_DIR/bin"
QMAP="$BIN_DIR/qmap"
NVRAM_TRACE="$HOME/vfiotrace.nvram.txt"
NVRAM_BIN="$BIN_DIR/nvram.bin"
NVRAM_TXT="$BIN_DIR/nvram.bin.txt"
FINAL_LOCAL="$HOME/brcmfmac43602-pcie.txt"
FIRMWARE_DEST="/lib/firmware/brcm/brcmfmac43602-pcie.txt"

PCI_NODE=""
MASTER_KEY=""
DETACHED=0
TMP_ARGS=""
QEMU_LOG=""
TRACE_PID=""

is_running() {
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null | tr -d '[:space:]' || true)
  [ -n "$st" ] && [[ "$st" != Z* ]]
}

domstate() {
  local out
  out=$(sudo virsh domstate "$1" 2>/dev/null) || out=""
  printf '%s' "$out" | tr '\r\n' '  ' | xargs
}

cleanup() {
  if [ -n "$TRACE_PID" ] && is_running "$TRACE_PID"; then
    sudo kill -TERM "$TRACE_PID" 2>/dev/null || true
    wait "$TRACE_PID" 2>/dev/null || true
  fi
  [ -n "$TMP_ARGS" ] && rm -f "$TMP_ARGS"
  [ -n "$QEMU_LOG" ] && rm -f "$QEMU_LOG"
  [ -n "$MASTER_KEY" ] && sudo rm -f "$MASTER_KEY" 2>/dev/null || true
  if [ "$DETACHED" -eq 1 ] && [ -n "$PCI_NODE" ]; then
    sudo virsh nodedev-reattach "$PCI_NODE" || true
  fi
}
trap cleanup EXIT

# 0. Confirm Windows VM is running, get country code, and locate its QEMU process
read -r -p "Confirm your Windows VM is currently running in Virt-Manager [y/N]: " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
  echo "Start your Windows VM first, then re-run this script."
  exit 1
fi

while [ -z "$CCODE" ]; do
  read -r -p "Enter your 2-letter country code (e.g. DE, GB, FR): " CCODE
done
CCODE="${CCODE^^}"

QEMU_LINE=$(ps -aef | grep '[q]emu-system-x86_64' | head -n 1 || true)
if [ -z "$QEMU_LINE" ]; then
  echo "Error: No running qemu-system-x86_64 process found." >&2
  exit 1
fi
QEMU_PID=$(awk '{print $2}' <<< "$QEMU_LINE")
echo "Found running QEMU process (PID $QEMU_PID)"

# Write trace event list in $HOME just before capturing QEMU arguments
echo "vfio_region_write" > "$EVENTS_FILE"

TMP_ARGS=$(mktemp)
sudo python3 - "$QEMU_PID" "$EVENTS_FILE" "$INPUT_LOG" > "$TMP_ARGS" <<'PYEOF'
import json, re, sys

pid, events_file, trace_log = sys.argv[1:4]

with open(f"/proc/{pid}/cmdline", "rb") as f:
    raw = [a.decode("utf-8", errors="surrogateescape") for a in f.read().split(b"\0") if a]

try:
    start = raw.index("/usr/bin/qemu-system-x86_64")
except ValueError:
    sys.exit("Error: /usr/bin/qemu-system-x86_64 not found in process cmdline")

try:
    end = next(i for i in range(start, len(raw)) if raw[i].endswith("timestamp=on"))
except StopIteration:
    sys.exit("Error: timestamp=on not found in process cmdline")

args = raw[start:end + 1]

vm_name = "win10"
pci_host = ""
master_key = ""
out = []
i = 0

while i < len(args):
    arg = args[i]

    if arg == "-S":
        i += 1
        continue

    if arg == "-name" and i + 1 < len(args):
        m = re.search(r"guest=([^,]+)", args[i + 1])
        vm_name = m.group(1) if m else args[i + 1].split(",")[0]
        out.extend([arg, args[i + 1]])
        i += 2
        continue

    if arg == "-object" and i + 1 < len(args) and args[i + 1].startswith("{"):
        obj = json.loads(args[i + 1])
        if obj.get("id") == "masterKey0" and "file" in obj:
            master_key = f"/tmp/{vm_name}-master-key.aes"
            obj["file"] = master_key
            out.extend([arg, json.dumps(obj, separators=(",", ":"))])
            i += 2
            continue
        out.extend([arg, args[i + 1]])
        i += 2
        continue

    if arg == "-chardev" and i + 1 < len(args) and "id=charmonitor" in args[i + 1]:
        val = re.sub(r"fd=\d+", f"path=/tmp/{vm_name}-monitor.sock", args[i + 1])
        out.extend([arg, val])
        i += 2
        continue

    if arg == "-netdev" and i + 1 < len(args) and args[i + 1].startswith("{"):
        obj = json.loads(args[i + 1])
        if obj.get("type") == "tap":
            obj = {"type": "user", "id": obj.get("id", "hostnet0")}
        out.extend([arg, json.dumps(obj, separators=(",", ":"))])
        i += 2
        continue

    if arg == "-device" and i + 1 < len(args):
        if args[i + 1].startswith("{"):
            obj = json.loads(args[i + 1])
            if obj.get("driver") == "vfio-pci":
                pci_host = obj.get("host", "")
                obj["x-no-mmap"] = True
                out.extend([arg, json.dumps(obj, separators=(",", ":"))])
                i += 2
                continue
        elif args[i + 1].startswith("vfio-pci,"):
            m = re.search(r"host=([^,]+)", args[i + 1])
            if m:
                pci_host = m.group(1)
            val = args[i + 1] if "x-no-mmap=" in args[i + 1] else f"{args[i + 1]},x-no-mmap=on"
            out.extend([arg, val])
            i += 2
            continue

    out.append(arg)
    i += 1

if not pci_host:
    sys.exit("Error: No vfio-pci device found in QEMU cmdline")

pci_node = "pci_" + re.sub(r"[:.]", "_", pci_host)
out.extend(["-trace", f"events={events_file},file={trace_log}"])

for item in (vm_name, pci_node, master_key, *out):
    sys.stdout.write(item + "\0")
PYEOF

mapfile -d '' -t PARSED < "$TMP_ARGS"
VM_NAME="${PARSED[0]}"
PCI_NODE="${PARSED[1]}"
MASTER_KEY="${PARSED[2]}"
QEMU_CMD=("${PARSED[@]:3}")

echo "Detected VM '$VM_NAME' with PCIe passthrough device '$PCI_NODE'"

# Stop the libvirt-managed VM and wait until libvirt fully releases the PCIe device
echo "Stopping libvirt VM '$VM_NAME' before launching traced QEMU..."
sudo virsh shutdown "$VM_NAME" >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  if [ "$(domstate "$VM_NAME")" = "shut off" ] && ! is_running "$QEMU_PID"; then
    break
  fi
  sleep 1
done

if [ "$(domstate "$VM_NAME")" != "shut off" ] || is_running "$QEMU_PID"; then
  echo "VM did not shut down within 30s; forcing stop..."
  sudo virsh destroy "$VM_NAME" >/dev/null 2>&1 || true
  for _ in $(seq 1 15); do
    if [ "$(domstate "$VM_NAME")" = "shut off" ] && ! is_running "$QEMU_PID"; then
      break
    fi
    sleep 1
  done
fi

STATE=$(domstate "$VM_NAME")
if [ "$STATE" != "shut off" ]; then
  echo "Error: Libvirt VM '$VM_NAME' is still in state '$STATE'; cannot detach $PCI_NODE." >&2
  exit 1
fi

# Bind the PCIe device to vfio-pci and create temporary runtime files in /tmp
sudo virsh nodedev-detach "$PCI_NODE"
DETACHED=1

if [ -n "$MASTER_KEY" ]; then
  sudo dd if=/dev/urandom of="$MASTER_KEY" bs=32 count=1 status=none
fi
sudo rm -f "/tmp/${VM_NAME}-monitor.sock" "$INPUT_LOG"

# Refresh sudo credential before backgrounding QEMU, then display a live countdown
sudo -v
QEMU_LOG=$(mktemp)
sudo timeout --signal=SIGTERM --kill-after=10s "${TRACE_SECONDS}s" "${QEMU_CMD[@]}" >"$QEMU_LOG" 2>&1 &
TRACE_PID=$!

REMAINING="$TRACE_SECONDS"
while [ "$REMAINING" -gt 0 ] && is_running "$TRACE_PID"; do
  printf '\rTracing QEMU... %3ds remaining' "$REMAINING"
  sleep 1
  REMAINING=$((REMAINING - 1))
done
printf '\rStopping traced QEMU...         '

set +e
wait "$TRACE_PID"
QEMU_RC=$?
set -e
TRACE_PID=""
printf '\rQEMU trace run finished.        \n'

if [ "$QEMU_RC" -ne 0 ] && [ "$QEMU_RC" -ne 124 ] && [ "$QEMU_RC" -ne 143 ]; then
  echo "Error: QEMU exited unexpectedly with status $QEMU_RC" >&2
  cat "$QEMU_LOG" >&2
  exit "$QEMU_RC"
fi

# Reattach the Wi-Fi PCIe device to the host before building qmap
echo "Reattaching $PCI_NODE to host..."
sudo virsh nodedev-reattach "$PCI_NODE"
DETACHED=0

# 1. Build qmap if not already compiled (wait for Wi-Fi + DNS first)
if [ ! -x "$QMAP" ]; then
  NET_READY=0
  for i in $(seq 0 "$NET_WAIT_SECONDS"); do
    if ip route show default | grep -q . && getent hosts github.com >/dev/null 2>&1; then
      NET_READY=1
      [ "$i" -gt 0 ] && printf '\rWi-Fi/DNS ready after %ds.          \n' "$i"
      break
    fi
    printf '\rWaiting for Wi-Fi to reconnect... %2ds/%ds' "$i" "$NET_WAIT_SECONDS"
    [ "$i" -lt "$NET_WAIT_SECONDS" ] && sleep 1
  done
  if [ "$NET_READY" -ne 1 ]; then
    printf '\n'
    echo "Error: Could not resolve github.com after ${NET_WAIT_SECONDS}s." >&2
    exit 1
  fi

  sudo apt install -y cmake libboost-dev libboost-iostreams-dev
  if [ ! -d "$REPO_DIR/.git" ]; then
    git clone https://github.com/sonals/macbookpro14-3.git "$REPO_DIR"
  fi
  mkdir -p "$BIN_DIR"
  (
    cd "$BIN_DIR"
    cmake ../src
    make -j"$(nproc)"
  )
fi

# 2. Extract NVRAM write range from VFIO trace log
sudo awk '
  index($0, "region2+0x26c960, 0xa5a5a5a5, 4)") { capture=1 }
  capture { print }
  index($0, "region2+0x26c978, 0x0, 4)") && capture {
    capture=0
    # Uncomment "exit" on the next line if you only want the first matching chunk:
    # exit
  }
' "$INPUT_LOG" > "$NVRAM_TRACE"

LINE_COUNT=$(wc -l < "$NVRAM_TRACE")
echo "Saved $LINE_COUNT lines to $NVRAM_TRACE"
if [ "$LINE_COUNT" -eq 0 ]; then
  echo "Error: No NVRAM trace lines matched in $INPUT_LOG (try increasing TRACE_SECONDS if Windows needed more than ${TRACE_SECONDS}s to boot)" >&2
  exit 1
fi

# 3. Convert trace to binary NVRAM and clean text entries
"$QMAP" "$NVRAM_TRACE" "$NVRAM_BIN"
tr '\000' '\n' < "$NVRAM_BIN" > "$NVRAM_TXT"

LC_ALL=C awk -v ccode="$CCODE" '
  { sub(/\r$/, "") }
  /^[[:print:]]+=[[:print:]]*$/ {
    if (/^ccode=/)  { print "ccode=" ccode; next }
    if (/^regrev=/) { print "regrev=0"; next }
    print
  }
' "$NVRAM_TXT" > "$FINAL_LOCAL"

if [ ! -s "$FINAL_LOCAL" ]; then
  echo "Error: $FINAL_LOCAL is empty after filtering" >&2
  exit 1
fi

echo "Wrote $(wc -l < "$FINAL_LOCAL") NVRAM entries to $FINAL_LOCAL (ccode=$CCODE, regrev=0)"
head -n 10 "$FINAL_LOCAL"

# 4. Install NVRAM firmware file and reload driver (device is already reattached)
sudo install -D -m 644 "$FINAL_LOCAL" "$FIRMWARE_DEST"
sudo modprobe -r brcmfmac_wcc 2>/dev/null || true
sudo modprobe -r brcmfmac 2>/dev/null || true
sudo modprobe brcmfmac

echo ""
echo "Firmware file has also been written to $FIRMWARE_DEST."
echo 'The system log should now show "using brcm/brcmfmac43602-pcie for chip BCM43602/1".'
echo "Note: This firmware is non-redistributable, so you cannot host it on any website."
