#!/bin/sh
set -eu

# Defaults (override with: ./measure_mic_spacing.sh [pipewire_source] [seconds] [temp_c])
TARGET="${1:-alsa_input.pci-0000_00_1f.3.analog-stereo}"
DURATION="${2:-8}"
TEMP_C="${3:-21}"

WAV_FILE=$(mktemp --suffix=.wav)
trap 'rm -f "$WAV_FILE"' EXIT INT TERM

printf 'Recording %ss from %s -- speak directly in front of the screen...\n' "$DURATION" "$TARGET"
rc=0
timeout -s INT "$DURATION" pw-record --target="$TARGET" --format=s16 --channels=2 --rate=48000 "$WAV_FILE" || rc=$?

if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$rc" -ne 130 ]; then
    exit "$rc"
fi

python3 - "$WAV_FILE" "$TEMP_C" <<'EOF'
import sys, wave, numpy as np

wav_path, temp_c = sys.argv[1], float(sys.argv[2])
with wave.open(wav_path) as w:
    fs = w.getframerate()
    x = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, 2).astype(float)

if len(x) < 1024:
    sys.exit("Error: recording too short.")

L, R = x[:, 0], x[:, 1]
if np.max(np.abs(L - R)) == 0:
    sys.exit("Error: L and R are identical (mono source?). Verify TARGET matches your stereo ALSA source name.")

rms_l, rms_r = np.sqrt(np.mean(L**2)), np.sqrt(np.mean(R**2))
if rms_l == 0 or rms_r == 0:
    sys.exit("Error: one or both channels are silent.")

L0, R0 = L - L.mean(), R - R.mean()
nfft = 1 << (2 * len(L) - 1).bit_length()
cc = np.fft.irfft(np.fft.rfft(R0, nfft) * np.conj(np.fft.rfft(L0, nfft)), nfft)

max_lag = min(200, len(L) // 2)
cc_win = np.concatenate((cc[-max_lag:], cc[:max_lag + 1]))
i = int(np.argmax(np.abs(cc_win)))
denom = cc_win[i - 1] - 2.0 * cc_win[i] + cc_win[i + 1] if 0 < i < len(cc_win) - 1 else 0.0
frac = 0.5 * (cc_win[i - 1] - cc_win[i + 1]) / denom if denom != 0.0 else 0.0

lag = (i - max_lag) + frac
sign = int(np.sign(cc_win[i]))
c = 331.3 + 0.606 * temp_c
dist_m = abs(lag) / fs * c
front = "FL (Left)" if lag > 0 else ("FR (Right)" if lag < 0 else "indeterminate (0 lag)")

print(f"RMS L/R ratio : {20 * np.log10(rms_l / rms_r):+.2f} dB")
print(f"Lag (R vs L)  : {lag:+.2f} samples ({dist_m * 100:.2f} cm at {temp_c:g} C)")
print(f"Polarity      : {sign:+d}")
print(f"Front mic     : {front}")
print(f"spacing_m     : {dist_m:.3f}")
EOF
