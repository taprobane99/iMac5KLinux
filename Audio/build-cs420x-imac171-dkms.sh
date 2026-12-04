#!/bin/sh
# build-cs420x-imac171-dkms.sh
# Downloads Linux 7.3 source, extracts only cs420x.c + private HDA headers,
# patches iMac17,1 (0x106b:0x8200) 4.0 speakers + DMIC1 + shared-pin HP support,
# and builds/installs via DKMS on Ubuntu 26.10.

set -eu

PKG_NAME="snd-hda-codec-cs420x-imac171"
PKG_VER="1.0"
KSRC_VER="7.3"
TARGET_KVER=$(uname -r)
CACHE_DIR="/var/cache/cs420x-imac171"
DKMS_SRC="/usr/src/${PKG_NAME}-${PKG_VER}"
TARBALL=""
UNINSTALL=0

usage() {
    cat <<'EOF'
Usage: sudo ./build-cs420x-imac171-dkms.sh [OPTIONS]

Options:
  --ksrc VER        Upstream kernel.org 7.x source version (default: 7.3)
  --kver KVER       Target installed kernel version for DKMS (default: uname -r)
  --tarball PATH    Use an existing linux-7.3*.tar.xz instead of downloading
  --uninstall       Remove the DKMS module and source tree cleanly
  -h, --help        Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --ksrc)      shift; KSRC_VER="${1:-}" ;;
        --kver)      shift; TARGET_KVER="${1:-}" ;;
        --tarball)   shift; TARBALL="${1:-}" ;;
        --uninstall) UNINSTALL=1 ;;
        -h|--help)   usage; exit 0 ;;
        *)           printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 1 ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    printf 'Run this script with sudo.\n' >&2
    exit 1
fi

if [ "$UNINSTALL" -eq 1 ]; then
    printf 'Removing DKMS package %s/%s...\n' "$PKG_NAME" "$PKG_VER"
    dkms remove -m "$PKG_NAME" -v "$PKG_VER" --all 2>/dev/null || true
    rm -rf "$DKMS_SRC"
    depmod -a "$TARGET_KVER"
    printf 'Removed. Stock module path: %s\n' "$(modinfo -k "$TARGET_KVER" -n snd-hda-codec-cs420x 2>/dev/null || echo unknown)"
    exit 0
fi

# 1. Install build prerequisites if missing
MISSING_PKGS=""
command -v dkms >/dev/null 2>&1    || MISSING_PKGS="$MISSING_PKGS dkms"
command -v make >/dev/null 2>&1    || MISSING_PKGS="$MISSING_PKGS build-essential"
command -v curl >/dev/null 2>&1    || MISSING_PKGS="$MISSING_PKGS curl"
command -v xz >/dev/null 2>&1      || MISSING_PKGS="$MISSING_PKGS xz-utils"
command -v python3 >/dev/null 2>&1 || MISSING_PKGS="$MISSING_PKGS python3"
[ -d "/lib/modules/${TARGET_KVER}/build" ] || MISSING_PKGS="$MISSING_PKGS linux-headers-${TARGET_KVER}"

if [ -n "$MISSING_PKGS" ]; then
    printf 'Installing missing packages:%s\n' "$MISSING_PKGS"
    apt-get update
    # shellcheck disable=SC2086
    apt-get install -y $MISSING_PKGS
fi

# 2. Download kernel 7.3 tarball (cached so reruns skip re-downloading)
if [ -z "$TARBALL" ]; then
    mkdir -p "$CACHE_DIR"
    TARBALL="${CACHE_DIR}/linux-${KSRC_VER}.tar.xz"
    URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-${KSRC_VER}.tar.xz"
    if [ ! -f "$TARBALL" ]; then
        printf 'Downloading %s...\n' "$URL"
        curl -fL --continue-at - -o "${TARBALL}.part" "$URL"
        mv "${TARBALL}.part" "$TARBALL"
    else
        printf 'Using cached tarball: %s\n' "$TARBALL"
    fi
fi

[ -f "$TARBALL" ] || { printf 'Tarball not found: %s\n' "$TARBALL" >&2; exit 1; }

# Detect top-level directory inside tarball (e.g. linux-7.3 or linux-7.3.7)
TOP_DIR=$(tar -tJf "$TARBALL" 2>/dev/null | head -n 1 | cut -d/ -f1)
[ -n "$TOP_DIR" ] || { printf 'Failed to read archive layout from %s\n' "$TARBALL" >&2; exit 1; }

# 3. Reset any previous DKMS installation and extract only needed HDA files
dkms remove -m "$PKG_NAME" -v "$PKG_VER" --all 2>/dev/null || true
rm -rf "$DKMS_SRC"
mkdir -p "$DKMS_SRC"

printf 'Extracting cs420x.c and private HDA headers from %s (%s)...\n' "$TARBALL" "$TOP_DIR"
tar --wildcards -xJf "$TARBALL" -C "$DKMS_SRC" --strip-components=1 \
    "${TOP_DIR}/sound/hda/codecs/cirrus/cs420x.c" \
    "${TOP_DIR}/sound/hda/common/*.h" \
    "${TOP_DIR}/sound/hda/codecs/*.h"

CS420X_C="${DKMS_SRC}/sound/hda/codecs/cirrus/cs420x.c"
[ -f "$CS420X_C" ] || { printf 'Missing %s after extraction\n' "$CS420X_C" >&2; exit 1; }
cp "$CS420X_C" "${CS420X_C}.orig"

# 4. Patch cs420x.c with iMac17,1 (0x106b:0x8200) quirk
printf 'Patching %s for iMac17,1 (0x106b:0x8200)...\n' "$CS420X_C"
python3 - "$CS420X_C" <<'PY'
import re, sys

path = sys.argv[1]
src = open(path, "r", encoding="utf-8").read()

def replace_once(text, pattern, repl, desc, flags=0):
    new_text, n = re.subn(pattern, repl, text, count=1, flags=flags)
    if n != 1:
        sys.exit(f"ERROR: Patch anchor not found ({desc})")
    return new_text

# 4a. Ensure <sound/jack.h> is included
if "<sound/jack.h>" not in src:
    src = replace_once(
        src,
        r"(#include\s+<sound/core\.h>\n)",
        r"\1#include <sound/jack.h>\n",
        "sound/core.h include",
    )

# 4b. Add jack pointer and shadow Speaker/Headphone DAC 0x03 state to struct cs_spec
src = replace_once(
    src,
    r"(struct\s+cs_spec\s*\{\s*\n\s*struct\s+hda_gen_spec\s+gen;\n)",
    r"\1"
    "\tstruct snd_jack *imac171_hp_jack;\n"
    "\tbool imac171_hp_present;\n"
    "\tunsigned int imac171_spk_vol[2];\n"
    "\tunsigned int imac171_spk_sw[2];\n"
    "\tunsigned int imac171_hp_vol[2];\n"
    "\tunsigned int imac171_hp_sw[2];\n",
    "struct cs_spec",
)

# 4c. Add enum IDs after CS420X_IMAC27
src = replace_once(
    src,
    r"(\bCS420X_IMAC27,\n)",
    r"\1\tCS420X_IMAC171,\n\tCS420X_IMAC171_FUNC,\n",
    "CS420X_IMAC27 enum",
)

# 4d. Insert iMac17,1 pin table, shared-DAC mixer controls, and jack-switching callbacks
imac171_helpers = """\
#define IMAC171_GPIO_HP\t\t0x04\t/* GPIO2: headphone amplifier */
#define IMAC171_GPIO_SPK\t0x08\t/* GPIO3: woofer amplifier */
#define IMAC171_GPIO_MASK\t(IMAC171_GPIO_HP | IMAC171_GPIO_SPK)
#define IMAC171_HP_PIN\t\t0x0a\t/* shared tweeter / 3.5 mm HP pin */
#define IMAC171_SHARED_DAC\t0x03\t/* DAC driving pin 0x0a */

/* iMac17,1: preserve native EFI 0x0e DMIC1 and 0x09/0x0d N/A; pair 0x0a/0x0b for 4.0 */
static const struct hda_pintbl imac171_pincfgs[] = {
\t{ 0x0a, 0x90100040 }, /* Front tweeters (shared 3.5 mm HP; clear NO_PRESENCE) */
\t{ 0x0b, 0x90100142 }, /* Rear woofers */
\t{}
};

static void cs420x_imac171_sync_dac03(struct hda_codec *codec)
{
\tstruct cs_spec *spec = codec->spec;
\tconst unsigned int *vol = spec->imac171_hp_present ?
\t\tspec->imac171_hp_vol : spec->imac171_spk_vol;
\tconst unsigned int *sw = spec->imac171_hp_present ?
\t\tspec->imac171_hp_sw : spec->imac171_spk_sw;
\tunsigned int ch;

\tfor (ch = 0; ch < 2; ch++) {
\t\tunsigned int val = (vol[ch] & HDA_AMP_VOLMASK) |
\t\t\t\t   (sw[ch] ? 0 : HDA_AMP_MUTE);
\t\tsnd_hda_codec_amp_update(codec, IMAC171_SHARED_DAC, ch,
\t\t\t\t\t HDA_OUTPUT, 0,
\t\t\t\t\t HDA_AMP_VOLMASK | HDA_AMP_MUTE, val);
\t}
}

static int imac171_vol_get(struct snd_kcontrol *kcontrol,
\t\t\t   struct snd_ctl_elem_value *ucontrol,
\t\t\t   const unsigned int *vol)
{
\tucontrol->value.integer.value[0] = vol[0];
\tucontrol->value.integer.value[1] = vol[1];
\treturn 0;
}

static int imac171_vol_put(struct snd_kcontrol *kcontrol,
\t\t\t   struct snd_ctl_elem_value *ucontrol,
\t\t\t   unsigned int *vol, bool is_hp)
{
\tstruct hda_codec *codec = snd_kcontrol_chip(kcontrol);
\tstruct cs_spec *spec = codec->spec;
\tunsigned int l = ucontrol->value.integer.value[0] & HDA_AMP_VOLMASK;
\tunsigned int r = ucontrol->value.integer.value[1] & HDA_AMP_VOLMASK;
\tint change = (vol[0] != l || vol[1] != r);

\tif (change) {
\t\tvol[0] = l;
\t\tvol[1] = r;
\t\tif (spec->imac171_hp_present == is_hp)
\t\t\tcs420x_imac171_sync_dac03(codec);
\t}
\treturn change;
}

static int imac171_sw_get(struct snd_kcontrol *kcontrol,
\t\t\t  struct snd_ctl_elem_value *ucontrol,
\t\t\t  const unsigned int *sw)
{
\tucontrol->value.integer.value[0] = sw[0];
\tucontrol->value.integer.value[1] = sw[1];
\treturn 0;
}

static int imac171_sw_put(struct snd_kcontrol *kcontrol,
\t\t\t  struct snd_ctl_elem_value *ucontrol,
\t\t\t  unsigned int *sw, bool is_hp)
{
\tstruct hda_codec *codec = snd_kcontrol_chip(kcontrol);
\tstruct cs_spec *spec = codec->spec;
\tunsigned int l = !!ucontrol->value.integer.value[0];
\tunsigned int r = !!ucontrol->value.integer.value[1];
\tint change = (sw[0] != l || sw[1] != r);

\tif (change) {
\t\tsw[0] = l;
\t\tsw[1] = r;
\t\tif (spec->imac171_hp_present == is_hp)
\t\t\tcs420x_imac171_sync_dac03(codec);
\t}
\treturn change;
}

static int imac171_spk_vol_get(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_vol_get(k, u, spec->imac171_spk_vol);
}

static int imac171_spk_vol_put(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_vol_put(k, u, spec->imac171_spk_vol, false);
}

static int imac171_spk_sw_get(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_sw_get(k, u, spec->imac171_spk_sw);
}

static int imac171_spk_sw_put(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_sw_put(k, u, spec->imac171_spk_sw, false);
}

static int imac171_hp_vol_get(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_vol_get(k, u, spec->imac171_hp_vol);
}

static int imac171_hp_vol_put(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_vol_put(k, u, spec->imac171_hp_vol, true);
}

static int imac171_hp_sw_get(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_sw_get(k, u, spec->imac171_hp_sw);
}

static int imac171_hp_sw_put(struct snd_kcontrol *k, struct snd_ctl_elem_value *u)
{
\tstruct cs_spec *spec = ((struct hda_codec *)snd_kcontrol_chip(k))->spec;
\treturn imac171_sw_put(k, u, spec->imac171_hp_sw, true);
}

static void cs420x_imac171_update_outputs(struct hda_codec *codec)
{
\tstruct cs_spec *spec = codec->spec;
\tbool hp_present = !!(snd_hda_codec_read(codec, IMAC171_HP_PIN, 0,
\t\t\t\t\t\tAC_VERB_GET_PIN_SENSE, 0) &
\t\t\t     AC_PINSENSE_PRESENCE);

\tspec->imac171_hp_present = hp_present;

\tsnd_hda_codec_write(codec, 0x01, 0,
\t\t\t    AC_VERB_SET_GPIO_MASK, spec->gpio_mask);
\tsnd_hda_codec_write(codec, 0x01, 0,
\t\t\t    AC_VERB_SET_GPIO_DIRECTION, spec->gpio_dir);

\tif (hp_present) {
\t\t/* Mute woofers, ground tweeter VREF_80 rail, enable HP amp */
\t\tsnd_hda_codec_write(codec, 0x0b, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL, 0x00);
\t\tsnd_hda_codec_write(codec, 0x0d, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL,
\t\t\t\t    AC_PINCTL_VREF_GRD);
\t\tspec->gpio_data = IMAC171_GPIO_HP;
\t\tsnd_hda_codec_write(codec, 0x01, 0,
\t\t\t\t    AC_VERB_SET_GPIO_DATA, spec->gpio_data);
\t\tsnd_hda_codec_write(codec, IMAC171_HP_PIN, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL,
\t\t\t\t    AC_PINCTL_OUT_EN);
\t} else {
\t\t/* Enable woofer GPIO, restore tweeter 0x0d VREF_80 rail and 0x0b */
\t\tspec->gpio_data = IMAC171_GPIO_SPK;
\t\tsnd_hda_codec_write(codec, 0x01, 0,
\t\t\t\t    AC_VERB_SET_GPIO_DATA, spec->gpio_data);
\t\tsnd_hda_codec_write(codec, 0x0d, 0,
\t\t\t\t    AC_VERB_SET_POWER_STATE, AC_PWRST_D0);
\t\tsnd_hda_codec_write(codec, 0x0d, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL,
\t\t\t\t    AC_PINCTL_VREF_80);
\t\tsnd_hda_codec_write(codec, IMAC171_HP_PIN, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL,
\t\t\t\t    AC_PINCTL_OUT_EN);
\t\tsnd_hda_codec_write(codec, 0x0b, 0,
\t\t\t\t    AC_VERB_SET_PIN_WIDGET_CONTROL,
\t\t\t\t    AC_PINCTL_OUT_EN);
\t}

\tcs420x_imac171_sync_dac03(codec);

\tif (spec->imac171_hp_jack)
\t\tsnd_jack_report(spec->imac171_hp_jack,
\t\t\t\thp_present ? SND_JACK_HEADPHONE : 0);
}

static void cs420x_imac171_hp_cb(struct hda_codec *codec,
\t\t\t\t struct hda_jack_callback *cb)
{
\tcs420x_imac171_update_outputs(codec);
}

static void cs420x_imac171_add_shared_hp_ctls(struct hda_codec *codec)
{
\tstruct cs_spec *spec = codec->spec;
\tstruct snd_kcontrol_new *knew;
\tstruct snd_kcontrol_new hp_vol = {};
\tstruct snd_kcontrol_new hp_sw = {};
\tint i;

\tsnd_array_for_each(&spec->gen.kctls, i, knew) {
\t\tif (!knew->name)
\t\t\tcontinue;
\t\tif (!strcmp(knew->name, "Speaker Playback Volume")) {
\t\t\tknew->get = imac171_spk_vol_get;
\t\t\tknew->put = imac171_spk_vol_put;
\t\t\thp_vol = *knew;
\t\t\thp_vol.name = "Headphone Playback Volume";
\t\t\thp_vol.get = imac171_hp_vol_get;
\t\t\thp_vol.put = imac171_hp_vol_put;
\t\t} else if (!strcmp(knew->name, "Speaker Playback Switch")) {
\t\t\tknew->get = imac171_spk_sw_get;
\t\t\tknew->put = imac171_spk_sw_put;
\t\t\thp_sw = *knew;
\t\t\thp_sw.name = "Headphone Playback Switch";
\t\t\thp_sw.get = imac171_hp_sw_get;
\t\t\thp_sw.put = imac171_hp_sw_put;
\t\t}
\t}

\tif (hp_vol.name)
\t\tsnd_hda_gen_add_kctl(&spec->gen, NULL, &hp_vol);
\tif (hp_sw.name)
\t\tsnd_hda_gen_add_kctl(&spec->gen, NULL, &hp_sw);
}

static void cs420x_fixup_imac171(struct hda_codec *codec,
\t\t\t\t const struct hda_fixup *fix, int action)
{
\tstruct cs_spec *spec = codec->spec;
\tstruct hda_jack_tbl *jack;

\tswitch (action) {
\tcase HDA_FIXUP_ACT_PRE_PROBE:
\t\tspec->gpio_mask = IMAC171_GPIO_MASK;
\t\tspec->gpio_dir = IMAC171_GPIO_MASK;
\t\tspec->gpio_data = IMAC171_GPIO_SPK;
\t\tspec->imac171_spk_vol[0] = 0x73;
\t\tspec->imac171_spk_vol[1] = 0x73;
\t\tspec->imac171_spk_sw[0] = 1;
\t\tspec->imac171_spk_sw[1] = 1;
\t\tspec->imac171_hp_vol[0] = 0x73;
\t\tspec->imac171_hp_vol[1] = 0x73;
\t\tspec->imac171_hp_sw[0] = 1;
\t\tspec->imac171_hp_sw[1] = 1;
\t\tbreak;
\tcase HDA_FIXUP_ACT_PROBE:
\t\tcs420x_imac171_add_shared_hp_ctls(codec);
\t\tsnd_hda_jack_detect_enable_callback(codec, IMAC171_HP_PIN,
\t\t\t\t\t\t    cs420x_imac171_hp_cb);
\t\tbreak;
\tcase HDA_FIXUP_ACT_BUILD:
\t\tspec->gen.automute_hook = cs420x_imac171_update_outputs;
\t\tsnd_jack_new(codec->card, "Headphone", SND_JACK_HEADPHONE,
\t\t\t     &spec->imac171_hp_jack, true, false);
\t\tbreak;
\tcase HDA_FIXUP_ACT_INIT:
\t\tjack = snd_hda_jack_tbl_get(codec, IMAC171_HP_PIN);
\t\tif (jack)
\t\t\tsnd_hda_codec_write(codec, IMAC171_HP_PIN, 0,
\t\t\t\t\t    AC_VERB_SET_UNSOLICITED_ENABLE,
\t\t\t\t\t    AC_USRSP_EN | jack->tag);
\t\tcs420x_imac171_update_outputs(codec);
\t\tbreak;
\t}
}

"""

src = replace_once(
    src,
    r"(static\s+const\s+struct\s+hda_fixup\s+cs420x_fixups\[\]\s*=\s*\{\n)",
    imac171_helpers +
    r"\1"
    "\t[CS420X_IMAC171] = {\n"
    "\t\t.type = HDA_FIXUP_PINS,\n"
    "\t\t.v.pins = imac171_pincfgs,\n"
    "\t\t.chained = true,\n"
    "\t\t.chain_id = CS420X_IMAC171_FUNC,\n"
    "\t},\n"
    "\t[CS420X_IMAC171_FUNC] = {\n"
    "\t\t.type = HDA_FIXUP_FUNC,\n"
    "\t\t.v.func = cs420x_fixup_imac171,\n"
    "\t},\n",
    "cs420x_fixups table",
)

# 4e. Add model=imac171 entry
src = replace_once(
    src,
    r"(\{\s*\.id\s*=\s*CS420X_IMAC27,\s*\.name\s*=\s*\"imac27\"\s*\},\n)",
    r'\1\t{ .id = CS420X_IMAC171, .name = "imac171" },\n',
    "cs420x_models imac27 entry",
)

# 4f. Add 0x106b:0x8200 quirk at top of cs420x_fixup_tbl so it wins before catch-alls
m = re.search(r"static\s+const\s+struct\s+(hda_quirk|snd_pci_quirk)\s+cs420x_fixup_tbl\[\]\s*=\s*\{\n", src)
if not m:
    sys.exit("ERROR: Patch anchor not found (cs420x_fixup_tbl)")
quirk_macro = "HDA_CODEC_QUIRK" if m.group(1) == "hda_quirk" else "SND_PCI_QUIRK"
src = (
    src[:m.end()]
    + f'\t{quirk_macro}(0x106b, 0x8200, "iMac 17,1", CS420X_IMAC171),\n'
    + src[m.end():]
)

open(path, "w", encoding="utf-8").write(src)
print(f"Patched successfully using {quirk_macro}().")
PY

diff -u "${CS420X_C}.orig" "$CS420X_C" > "${DKMS_SRC}/imac171.patch" || true

# 5. Generate out-of-tree Kbuild Makefile (using printf so literal tabs survive copy/paste)
printf '%s\n' \
    'KDIR ?= /lib/modules/$(shell uname -r)/build' \
    '' \
    'obj-m := snd-hda-codec-cs420x.o' \
    'snd-hda-codec-cs420x-y := sound/hda/codecs/cirrus/cs420x.o' \
    '' \
    'ccflags-y += -I$(src)/sound/hda/common -I$(src)/sound/hda/codecs -I$(src)/sound/hda/codecs/cirrus' \
    '' \
    'all:' \
    '	$(MAKE) -C $(KDIR) M=$(CURDIR) modules' \
    '' \
    'clean:' \
    '	$(MAKE) -C $(KDIR) M=$(CURDIR) clean' \
    > "${DKMS_SRC}/Makefile"

# 6. Generate dkms.conf (installs to /updates/dkms to override Ubuntu stock module)
cat <<EOF > "${DKMS_SRC}/dkms.conf"
PACKAGE_NAME="${PKG_NAME}"
PACKAGE_VERSION="${PKG_VER}"
BUILT_MODULE_NAME[0]="snd-hda-codec-cs420x"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
MAKE[0]="make KDIR=\${kernel_source_dir} all"
CLEAN="make KDIR=\${kernel_source_dir} clean"
EOF

# 7. Build and install via DKMS
printf 'Building and installing DKMS module for kernel %s...\n' "$TARGET_KVER"
dkms add -m "$PKG_NAME" -v "$PKG_VER"
dkms build -m "$PKG_NAME" -v "$PKG_VER" -k "$TARGET_KVER"
dkms install -m "$PKG_NAME" -v "$PKG_VER" -k "$TARGET_KVER" --force
depmod -a "$TARGET_KVER"

# 8. Post-install verification & modprobe override check
printf '\n=== Installed Module ===\n'
dkms status "$PKG_NAME"
modinfo -k "$TARGET_KVER" -n snd-hda-codec-cs420x

if grep -rnE "model=imac27|imac171-hda\.fw" /etc/modprobe.d/ 2>/dev/null; then
    printf '\nWARNING: Remove or comment out the model=imac27 / patch= line(s) above so\n'
    printf 'HDA_CODEC_QUIRK(0x106b, 0x8200) auto-selects CS420X_IMAC171 on load.\n'
fi

printf '\nSaved exact applied diff to: %s/imac171.patch\n' "$DKMS_SRC"
printf 'Done. Reboot (or stop PipeWire and reload snd_hda_codec_cs420x) to activate.\n'
