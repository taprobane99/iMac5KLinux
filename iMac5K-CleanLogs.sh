#!/bin/bash
set -eEuo pipefail

# ==============================================================================
# Helpers & Terminal Styling
# ==============================================================================
if [ -t 1 ]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' BLUE=$'\033[1;34m' GREEN=$'\033[1;32m'
    YELLOW=$'\033[1;33m' RED=$'\033[1;31m' CYAN=$'\033[1;36m' RESET=$'\033[0m'
else
    BOLD="" DIM="" BLUE="" GREEN="" YELLOW="" RED="" CYAN="" RESET=""
fi

EQ=$(printf '%80s' '' | tr ' ' '=')
DA=$(printf '%80s' '' | tr ' ' '-')

info()    { echo "  ${BLUE}ℹ${RESET}  $1"; }
success() { echo "  ${GREEN}✔${RESET}  $1"; }
warn()    { echo "  ${YELLOW}⚠${RESET}  $1"; }
error()   { echo "  ${RED}✖${RESET}  $1"; }
confirm() { local a; read -r -p "  $1 [y/N]: " a; [[ "${a}" =~ ^[Yy]$ ]]; }

trap 'rc=$?; echo ""; error "Script stopped unexpectedly (Line $LINENO, Exit Code $rc)."' ERR

# ==============================================================================
# Pre-Flight Checks
# ==============================================================================
clear 2>/dev/null || true
printf '%s\n%s\n%s\n\n' \
    "${BLUE}${EQ}${RESET}" \
    "${BOLD}                   🖥️  Intel iMac Ubuntu Log Cleanup Tool                      ${RESET}" \
    "${BLUE}${EQ}${RESET}"

if [ "${EUID}" -eq 0 ]; then
    error "Please do not run this script with 'sudo' or as root."
    info "Run it as your normal user: ${BOLD}./$(basename "$0")${RESET}"
    exit 1
fi

if [ ! -f /etc/os-release ]; then
    error "Cannot identify OS ('/etc/os-release' is missing). Ubuntu/Debian only."
    exit 1
fi
. /etc/os-release
if [[ ! "${ID:-}" =~ ^(debian|ubuntu|linuxmint)$ && ! "${ID_LIKE:-}" =~ (debian|ubuntu) ]]; then
    error "Unsupported distribution ('${ID:-unknown}'). Designed for Ubuntu/Debian installs."
    exit 1
fi

# Detect current state of each item
if systemctl list-unit-files --no-legend thermald.service 2>/dev/null | grep -q '^thermald\.service'; then
    THERMALD_STATE=$(systemctl is-enabled thermald.service 2>/dev/null || true)
else
    THERMALD_STATE="not-installed"
fi

if dpkg-query -W -f='${Status}\n' brltty 2>/dev/null | grep -q '^install ok installed$'; then
    BRLTTY_INSTALLED=true
else
    BRLTTY_INSTALLED=false
fi

# ==============================================================================
# Describe Items Before Prompting
# ==============================================================================
echo "  ${BOLD}Planned Log Cleanup Items:${RESET}"
echo "${BLUE}${DA}${RESET}"

if [[ "${THERMALD_STATE}" == "masked"* ]]; then
    THERMALD_BADGE="${GREEN}[Already masked]${RESET}"
elif [ "${THERMALD_STATE}" = "not-installed" ]; then
    THERMALD_BADGE="${DIM}[Not installed]${RESET}"
else
    THERMALD_BADGE="${YELLOW}[Status: ${THERMALD_STATE}]${RESET}"
fi

if [ "${BRLTTY_INSTALLED}" = true ]; then
    BRLTTY_BADGE="${YELLOW}[Installed]${RESET}"
else
    BRLTTY_BADGE="${GREEN}[Not installed]${RESET}"
fi

echo "  ${BOLD}1) Thermal Daemon (thermald.service)${RESET}  ${THERMALD_BADGE}"
echo "     ${CYAN}What it does:${RESET} Intel's Linux thermal daemon for managing CPU temperatures"
echo "                   using standard PC ACPI and Intel DPTF thermal tables."
echo "     ${CYAN}Why remove:${RESET}   Apple's Intel iMac EFI omits these tables, causing thermald"
echo "                   to fail ('THD engine init failed') and restart in a loop."
echo "                   Your iMac's hardware SMC handles thermal safety directly."
echo "     ${DIM}Commands:     sudo systemctl disable --now thermald.service${RESET}"
echo "     ${DIM}              sudo systemctl mask thermald.service${RESET}"
echo ""
echo "  ${BOLD}2) Braille Display Driver (brltty)${RESET}  ${BRLTTY_BADGE}"
echo "     ${CYAN}What it does:${RESET} Background service and udev rules providing console support"
echo "                   for refreshable USB/serial Braille displays."
echo "     ${CYAN}Why remove:${RESET}   Its udev rules (85-brltty.rules) log repeated syntax warnings"
echo "                   at boot. Unless you use a Braille display, removing it clears"
echo "                   those warnings and avoids occasional USB-serial conflicts."
echo "     ${DIM}Command:      sudo apt-get remove -y brltty${RESET}"
echo "${BLUE}${DA}${RESET}"
echo ""

# ==============================================================================
# Per-Item Confirmation
# ==============================================================================
DO_THERMALD=false
DO_BRLTTY=false

if [[ "${THERMALD_STATE}" != "masked"* && "${THERMALD_STATE}" != "not-installed" ]]; then
    confirm "1) Disable and mask thermald.service?" && DO_THERMALD=true
else
    info "1) Skipping thermald.service (${THERMALD_STATE})."
fi

if [ "${BRLTTY_INSTALLED}" = true ]; then
    confirm "2) Remove brltty package?" && DO_BRLTTY=true
else
    info "2) Skipping brltty (already not installed)."
fi

if [ "${DO_THERMALD}" = false ] && [ "${DO_BRLTTY}" = false ]; then
    echo ""
    info "No changes selected. Exiting without modifying your system."
    exit 0
fi

# ==============================================================================
# Apply Selected Changes
# ==============================================================================
echo ""
info "Administrative privileges (sudo) are required to apply the selected changes."
sudo -v

if [ "${DO_THERMALD}" = true ]; then
    echo ""
    info "Disabling and masking thermald.service..."
    sudo systemctl disable --now thermald.service
    sudo systemctl mask thermald.service
    success "thermald.service disabled and masked."
fi

if [ "${DO_BRLTTY}" = true ]; then
    echo ""
    info "Removing brltty..."
    sudo apt-get remove -y brltty
    success "brltty removed."
fi

# ==============================================================================
# Summary
# ==============================================================================
printf '\n%s\n%s  ✔ LOG CLEANUP COMPLETE%s\n%s\n' \
    "${GREEN}${EQ}${RESET}" "${GREEN}${BOLD}" "${RESET}" "${GREEN}${EQ}${RESET}"
echo "  ${BOLD}To undo these changes later if needed:${RESET}"
[ "${DO_THERMALD}" = true ] && echo "  • Restore thermald: ${DIM}sudo systemctl unmask thermald.service && sudo systemctl enable --now thermald.service${RESET}"
[ "${DO_BRLTTY}" = true ]   && echo "  • Restore brltty:   ${DIM}sudo apt install brltty${RESET}"
echo "${GREEN}${EQ}${RESET}"
