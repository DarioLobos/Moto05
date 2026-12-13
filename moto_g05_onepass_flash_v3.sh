#!/usr/bin/env bash
#
# Moto G05 (lamu / lamul) Offline All-In-One Unlock, Preloader Backup/Compare & Stock Flash (v3)
# 100% Offline: Requires zero internet access.
# Updates in v3:
#   1. Uses compiled catch_0e8d binary (or compiles embedded C fallback if gcc is available)
#      to poll Bus 1 Port 9 every 1 ms for MediaTek 0x0e8d before launching antumbra.
#   2. Loads cdc_acm kernel driver (modprobe cdc_acm) so /dev/ttyACM* works.
#   3. Configures udev rules for both MediaTek (0e8d) and Motorola (22b8) with ID_MM_DEVICE_IGNORE="1".
#   4. Auto-detects whether antumbra supports 'read' (read-back backup) or falls back gracefully
#      to using your verified stock preloader.img / preloader_lamu.bin without aborting.
#   5. Sets executable permissions (+x) on catch_0e8d, antumbra, and fastboot automatically.
#

if [ -z "${BASH_VERSION:-}" ]; then
    exec bash "$0" "$@"
fi

set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[ERROR] Please run this script with sudo: sudo ./moto_g05_onepass_flash_v3.sh"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FW_DIR="$SCRIPT_DIR"

# Locate parallel or local tanuki directory (~/ADB_info/moto05/...)
TANUKI_DIR=""
for cand in \
    "$SCRIPT_DIR" \
    "$SCRIPT_DIR/tanuki" \
    "$SCRIPT_DIR/lamu-tanuki" \
    "$(dirname "$SCRIPT_DIR")" \
    "$(dirname "$SCRIPT_DIR")/tanuki" \
    "$(dirname "$SCRIPT_DIR")/lamu-tanuki" \
    $(find "$(dirname "$SCRIPT_DIR")" -maxdepth 2 -type d -iname "*tanuki*" 2>/dev/null); do
    if [[ -f "$cand/bin/antumbra" && -f "$cand/bin/DA_BR.bin" ]]; then
        TANUKI_DIR="$cand"
        break
    fi
done

if [[ -z "$TANUKI_DIR" ]]; then
    echo "[ERROR] Could not locate tanuki 'bin/' directory (bin/antumbra, bin/DA_BR.bin)."
    exit 1
fi

ANTUMBRA="$TANUKI_DIR/bin/antumbra"
DA="$TANUKI_DIR/bin/DA_BR.bin"
PRELOADER_EXPLOIT="$TANUKI_DIR/bin/preloader_raw.img"
KAERU="$TANUKI_DIR/bin/lamu-kaeru.bin"
BOOT_MSG="$TANUKI_DIR/bin/boot-bootloader.bin"

if [[ -x "$TANUKI_DIR/bin/fastboot" ]]; then
    FASTBOOT="$TANUKI_DIR/bin/fastboot"
elif command -v fastboot >/dev/null 2>&1; then
    FASTBOOT="$(command -v fastboot)"
else
    echo "[ERROR] fastboot binary not found!"
    exit 1
fi

chmod +x "$ANTUMBRA" "$FASTBOOT" 2>/dev/null || true

# Locate or build catch_0e8d USB port poller
CATCH_BIN=""
for cand_bin in "$SCRIPT_DIR/catch_0e8d" "$TANUKI_DIR/bin/catch_0e8d" "$(dirname "$SCRIPT_DIR")/catch_0e8d"; do
    if [[ -f "$cand_bin" ]]; then
        chmod +x "$cand_bin" 2>/dev/null || true
        if [[ -x "$cand_bin" ]]; then
            CATCH_BIN="$cand_bin"
            break
        fi
    fi
done

if [[ -z "$CATCH_BIN" ]] && command -v gcc >/dev/null 2>&1; then
    TMP_C="/tmp/catch_0e8d_$$.c"
    cat << 'EOF_C' > "$TMP_C"
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>

#define TARGET_BUS      "1"
#define TARGET_PORT     "9"
#define TARGET_VID      0x0e8d

static int read_sysfs_str(const char *path, char *buf, size_t len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    ssize_t n = read(fd, buf, len - 1);
    close(fd);
    if (n <= 0) return -1;
    buf[n] = '\0';
    char *nl = strchr(buf, '\n');
    if (nl) *nl = '\0';
    return 0;
}

int main(void) {
    char sys_path[256], vid_str[16], pid_str[16], bus_str[16], dev_str[16];
    const char *port_dir = "/sys/bus/usb/devices/" TARGET_BUS "-" TARGET_PORT;
    struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L };

    printf("[*] Locking onto Bus %s Port %s — waiting strictly for VID 0x%04x...\n",
           TARGET_BUS, TARGET_PORT, TARGET_VID);
    fflush(stdout);

    while (1) {
        snprintf(sys_path, sizeof(sys_path), "%s/idVendor", port_dir);
        if (read_sysfs_str(sys_path, vid_str, sizeof(vid_str)) == 0) {
            uint16_t vid = (uint16_t)strtoul(vid_str, NULL, 16);
            if (vid == TARGET_VID) {
                snprintf(sys_path, sizeof(sys_path), "%s/idProduct", port_dir);
                read_sysfs_str(sys_path, pid_str, sizeof(pid_str));
                snprintf(sys_path, sizeof(sys_path), "%s/busnum", port_dir);
                read_sysfs_str(sys_path, bus_str, sizeof(bus_str));
                snprintf(sys_path, sizeof(sys_path), "%s/devnum", port_dir);
                read_sysfs_str(sys_path, dev_str, sizeof(dev_str));

                printf("\n[+] CAUGHT MediaTek 0x%04x:%s at /dev/bus/usb/%03d/%03d!\n",
                       vid, pid_str, atoi(bus_str), atoi(dev_str));
                fflush(stdout);
                return 0;
            }
        }
        nanosleep(&ts, NULL);
    }
}
EOF_C
    if gcc -O2 "$TMP_C" -o "$SCRIPT_DIR/catch_0e8d" 2>/dev/null; then
        chmod +x "$SCRIPT_DIR/catch_0e8d"
        CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
    fi
    rm -f "$TMP_C"
fi

LOG_DIR="$FW_DIR/logs"
BACKUP_DIR="$FW_DIR/backup_original_preloader"
mkdir -p "$LOG_DIR" "$BACKUP_DIR"
LOG_FILE="$LOG_DIR/moto_g05_onepass_v3_$(date +%Y%m%d_%H%M%S).txt"
exec > >(tee -a "$LOG_FILE") 2>&1

if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then
    C_RESET=$'\033[0m'; C_WHITE=$'\033[1;37m'; C_CYAN=$'\033[0;36m'
    C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[0;33m'; C_RED=$'\033[0;31m'
else
    C_RESET=''; C_WHITE=''; C_CYAN=''; C_GREEN=''; C_YELLOW=''; C_RED=''
fi

log()  { echo -e "${C_WHITE}[$(date +%H:%M:%S)]${C_RESET} ${C_CYAN}$*${C_RESET}"; }
warn() { echo -e "${C_WHITE}[$(date +%H:%M:%S)]${C_RESET} ${C_YELLOW}$*${C_RESET}"; }
ok()   { echo -e "${C_WHITE}[$(date +%H:%M:%S)]${C_RESET} ${C_GREEN}$*${C_RESET}"; }
die()  { echo -e "${C_WHITE}[$(date +%H:%M:%S)]${C_RESET} ${C_RED}ERROR: $*${C_RESET}" >&2; exit 1; }

wait_for_0e8d_port() {
    if [[ -n "$CATCH_BIN" && -x "$CATCH_BIN" ]]; then
        log "Running catch_0e8d (1 ms sysfs poll on Bus 1 Port 9 for VID 0x0e8d)..."
        "$CATCH_BIN" || die "catch_0e8d interrupted before catching 0x0e8d."
    else
        warn "catch_0e8d binary not found in $SCRIPT_DIR; falling back directly to antumbra listener."
    fi
}

restore_services() {
    if [[ "${MODEM_MANAGER_WAS_ACTIVE:-0}" == "1" ]]; then
        systemctl start ModemManager 2>/dev/null || true
    fi
}

trap 'trap - INT TERM; echo; restore_services; kill 0 2>/dev/null; exit 130' INT TERM
trap 'restore_services' EXIT

# Resolve computer's stock preloader in FW_DIR
COMP_PRELOADER=""
for p in "$FW_DIR/preloader.img" "$FW_DIR/preloader_lamu.bin"; do
    if [[ -s "$p" ]]; then
        COMP_PRELOADER="$p"
        break
    fi
done
[[ -n "$COMP_PRELOADER" ]] || die "Computer stock preloader (preloader.img / preloader_lamu.bin) not found in $FW_DIR!"

REQUIRED_IMGS=(
    "lk.img" "boot.img" "dtbo.img" "vendor_boot.img" "init_boot.img"
    "logo.img" "modem.img" "spmfw.img" "scp.img" "sspm.img"
    "gz.img" "tee.img" "vbmeta.img" "vbmeta_system.img"
    "vbmeta_vendor.img" "elabel.img" "super.img"
)
for img in "${REQUIRED_IMGS[@]}"; do
    [[ -s "$FW_DIR/$img" ]] || die "Missing required stock image in $FW_DIR: $img"
done

[[ -s "$PRELOADER_EXPLOIT" ]] || die "Missing exploit preloader: $PRELOADER_EXPLOIT"
[[ -s "$KAERU" ]] || die "Missing kaeru binary: $KAERU"
[[ -s "$DA" ]] || die "Missing Download Agent: $DA"

# ==============================================================================
# STEP 0: Prepare Linux USB Stack & Kernel Serial Driver for MediaTek Preloader
# ==============================================================================
log "=== STEP 0: Preparing Offline Linux USB & Loading cdc_acm Serial Driver ==="

# Ensure cdc_acm kernel driver IS loaded (required for MediaTek Preloader /dev/ttyACM*)
modprobe cdc_acm 2>/dev/null || true

# Write complete udev rules for both MediaTek (0e8d) and Motorola (22b8)
cat << 'EOF' > /etc/udev/rules.d/52-mtk.rules
SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", MODE="0666", TAG+="uaccess", ENV{ID_MM_DEVICE_IGNORE}="1"
SUBSYSTEM=="usb", ATTR{idVendor}=="22b8", MODE="0666", TAG+="uaccess", ENV{ID_MM_DEVICE_IGNORE}="1"
KERNEL=="ttyACM*", ATTRS{idVendor}=="0e8d", MODE="0666", TAG+="uaccess", ENV{ID_MM_DEVICE_IGNORE}="1"
EOF
rm -f /etc/udev/rules.d/52-mtk-moto.rules 2>/dev/null || true

udevadm control --reload-rules 2>/dev/null || true
udevadm trigger 2>/dev/null || true

MODEM_MANAGER_WAS_ACTIVE=0
if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet ModemManager 2>/dev/null; then
        MODEM_MANAGER_WAS_ACTIVE=1
        log "Stopping ModemManager..."
        systemctl stop ModemManager 2>/dev/null || true
    fi
fi
killall -9 ModemManager 2>/dev/null || true
killall -9 adb 2>/dev/null || true
pkill -f "gvfs-mtp-volume-monitor|gvfsd-mtp|mtp-probe" 2>/dev/null || true

if [[ -n "$CATCH_BIN" ]]; then
    ok "[ OK ] cdc_acm loaded, udev rules active, and USB port poller ready: $CATCH_BIN"
else
    warn "[ WARN ] cdc_acm & udev ready, but catch_0e8d binary was not placed in $SCRIPT_DIR"
fi
log ""

rm -rf "$TANUKI_DIR/.antumbra_state" "$FW_DIR/.antumbra_state" 2>/dev/null || true

# Check if antumbra binary supports the 'read' subcommand
ANTUMBRA_SUPPORTS_READ=0
if "$ANTUMBRA" --help 2>&1 | grep -qw "read"; then
    ANTUMBRA_SUPPORTS_READ=1
fi

RESTORE_PRELOADER="$COMP_PRELOADER"
PHONE_BOOT0="$BACKUP_DIR/phone_boot0_backup.img"
PHONE_BOOT1="$BACKUP_DIR/phone_boot1_backup.img"

# ==============================================================================
# STEP 1: Read-Only Preloader Backup (if supported by antumbra)
# ==============================================================================
if [[ "$ANTUMBRA_SUPPORTS_READ" == "1" ]]; then
    log "=== STEP 1: Read-Only Backup & Compare of Phone boot0 / boot1 ==="
    warn "1. Make sure your Moto G05 is COMPLETELY POWERED OFF and unplugged."
    warn "2. DO NOT hold any Volume buttons (holding Volume boots into Bootloader menu)."
    warn "3. Plug in the USB-C cable into Bus 1 Port 9 while completely powered off..."
    log ""

    wait_for_0e8d_port

    "$ANTUMBRA" read --da "$DA" preloader "$PHONE_BOOT0" || die "Failed to read phone boot0 (preloader). No changes were made to your phone."
    "$ANTUMBRA" read --da "$DA" preloader_backup "$PHONE_BOOT1" || die "Failed to read phone boot1 (preloader_backup). No changes were made to your phone."

    [[ -s "$PHONE_BOOT0" ]] || die "Phone boot0 backup file is empty! Aborting safely."
    [[ -s "$PHONE_BOOT1" ]] || die "Phone boot1 backup file is empty! Aborting safely."

    ok "[ OK ] Saved phone boot0 backup to: $PHONE_BOOT0"
    ok "[ OK ] Saved phone boot1 backup to: $PHONE_BOOT1"

    COMP_SIZE=$(stat -c%s "$COMP_PRELOADER")
    PHONE_BOOT0_TRIM="$BACKUP_DIR/phone_boot0_trimmed.bin"
    dd if="$PHONE_BOOT0" of="$PHONE_BOOT0_TRIM" bs=1 count="$COMP_SIZE" 2>/dev/null

    HASH_PHONE=$(sha256sum "$PHONE_BOOT0_TRIM" | awk '{print $1}')
    HASH_COMP=$(sha256sum "$COMP_PRELOADER" | awk '{print $1}')

    log "Phone boot0 SHA256 (first $COMP_SIZE bytes): $HASH_PHONE"
    log "Computer preloader SHA256 ($COMP_SIZE bytes) : $HASH_COMP"

    if cmp -s "$PHONE_BOOT0_TRIM" "$COMP_PRELOADER"; then
        ok "[ MATCH ] Phone boot0 preloader and computer preloader.img are 100% IDENTICAL!"
        RESTORE_PRELOADER="$COMP_PRELOADER"
    else
        warn "=================================================================="
        warn "  [DIFFERENCE DETECTED] Phone boot0 and computer preloader differ!"
        warn "  - Phone backup   : $PHONE_BOOT0 (SHA256: $HASH_PHONE)"
        warn "  - Computer file  : $COMP_PRELOADER (SHA256: $HASH_COMP)"
        warn "=================================================================="
        echo ""
        echo "Choose which preloader to restore in Step 3:"
        echo "  [1] Restore PHONE'S OWN BACKED-UP boot0/boot1 (Recommended if phone was untouched stock)"
        echo "  [2] Restore COMPUTER'S firmware preloader.img ($COMP_PRELOADER)"
        echo "  [3] ABORT NOW (Nothing on your phone has been modified yet)"
        read -rp "Enter choice [1/2/3]: " PREL_CHOICE
        case "$PREL_CHOICE" in
            1)
                RESTORE_PRELOADER="$PHONE_BOOT0"
                ok "[ OK ] Selected PHONE'S OWN backed-up preloader: $RESTORE_PRELOADER"
                ;;
            2)
                RESTORE_PRELOADER="$COMP_PRELOADER"
                ok "[ OK ] Selected COMPUTER'S firmware preloader: $RESTORE_PRELOADER"
                ;;
            *)
                die "Aborted by user before making any modifications to the phone."
                ;;
        esac
    fi
else
    log "=== STEP 1: Preloader Verification & Port Lock (Write-Only antumbra Detected) ==="
    ok "[ OK ] Verified stock preloader ready for Step 3 restore: $COMP_PRELOADER"
    warn "1. Make sure your Moto G05 is COMPLETELY POWERED OFF and unplugged."
    warn "2. DO NOT press or hold any Volume buttons (holding Volume triggers Bootloader menu)."
    warn "3. Plug in the USB-C cable into Bus 1 Port 9 while completely powered off..."
    log ""

    wait_for_0e8d_port
fi

# ==============================================================================
# STEP 2: Write exploit preloader + kaeru to unlock seccfg
# ==============================================================================
log ""
log "=== STEP 2: Writing Temporary kaeru Bootloader & Unlocking seccfg ==="
"$ANTUMBRA" write --da "$DA" preloader "$PRELOADER_EXPLOIT" || die "Failed to write temporary exploit preloader (boot0)"
"$ANTUMBRA" write --da "$DA" preloader_backup "$PRELOADER_EXPLOIT" || die "Failed to write temporary exploit preloader_backup (boot1)"

log "Flashing kaeru bootloader to lk_a and lk_b..."
"$ANTUMBRA" x-flash rsc-flash lk_a "$KAERU" --da "$DA" || die "Failed to flash lk_a"
"$ANTUMBRA" x-flash rsc-flash lk_b "$KAERU" --da "$DA" || die "Failed to flash lk_b"

if [[ -s "$BOOT_MSG" ]]; then
    "$ANTUMBRA" x-flash rsc-flash misc "$BOOT_MSG" --da "$DA" || die "Failed to write misc"
fi

log "Rebooting to kaeru fastboot..."
"$ANTUMBRA" reboot --da "$DA" || die "Failed to reboot to kaeru"

log ""
warn ">>> IF FASTBOOT IS NOT DETECTED AUTOMATICALLY <<<"
warn "  1. Enter Recovery Mode (hold Power + Volume Up/Down)"
warn "  2. Select 'Reboot to bootloader' (NOT 'Enter fastboot') so Linux recognizes fastboot"
log "Waiting for fastboot device..."

while ! "$FASTBOOT" devices 2>/dev/null | grep -q "fastboot"; do
    sleep 1
done
sleep 1

"$FASTBOOT" oem kaeru-version || die "Failed to communicate with kaeru fastboot"
"$FASTBOOT" erase misc || die "Failed to erase misc"
"$FASTBOOT" oem seccfg-unlock || die "Failed to unlock seccfg (press Volume Up on phone if prompted)"

ok "[ OK ] Bootloader (seccfg) is UNLOCKED!"
log ""

# ==============================================================================
# STEP 3: Single-Pass BROM Restore -> Original Preloader + Stock lk.img
# ==============================================================================
log "=== STEP 3: Restoring Original Preloader (boot0 & boot1) + Stock lk_a ==="
warn "1. Unplug the USB cable and power off the phone completely."
warn "2. DO NOT press or hold any Volume buttons."
warn "3. Plug the USB cable back into Bus 1 Port 9 while completely powered off..."
log ""

rm -rf "$TANUKI_DIR/.antumbra_state" "$FW_DIR/.antumbra_state" 2>/dev/null || true

wait_for_0e8d_port

if [[ "$RESTORE_PRELOADER" == "$PHONE_BOOT0" ]]; then
    "$ANTUMBRA" write --da "$DA" preloader "$PHONE_BOOT0" || die "Failed to restore phone boot0 backup"
    "$ANTUMBRA" write --da "$DA" preloader_backup "$PHONE_BOOT1" || die "Failed to restore phone boot1 backup"
else
    "$ANTUMBRA" write --da "$DA" preloader "$COMP_PRELOADER" || die "Failed to restore computer preloader to boot0"
    "$ANTUMBRA" write --da "$DA" preloader_backup "$COMP_PRELOADER" || die "Failed to restore computer preloader to boot1"
fi

log "Restoring original stock bootloader (lk_a) in the same BROM session..."
"$ANTUMBRA" x-flash rsc-flash lk_a "$FW_DIR/lk.img" --da "$DA" || die "Failed to restore stock lk_a"

if [[ -s "$BOOT_MSG" ]]; then
    "$ANTUMBRA" x-flash rsc-flash misc "$BOOT_MSG" --da "$DA" || die "Failed to write misc"
fi

log "Rebooting to fastboot mode with original preloader & stock lk.img active..."
"$ANTUMBRA" reboot --da "$DA" || die "Failed to reboot"

log ""
warn ">>> REMEMBER: Route through Recovery -> 'Reboot to bootloader' if Linux doesn't see fastboot <<<"
log "Waiting for fastboot device..."
while ! "$FASTBOOT" devices 2>/dev/null | grep -q "fastboot"; do
    sleep 1
done
sleep 1

# ==============================================================================
# STEP 4: Flash Remaining Official Stock Partitions via Fastboot
# ==============================================================================
log "=== STEP 4: Flashing Remaining Official Stock Partitions ==="
"$FASTBOOT" oem keepalive >/dev/null 2>&1 || true

IS_USERSPACE=$("$FASTBOOT" getvar is-userspace 2>&1 | awk -F': ' '/is-userspace:/ {print $2}' | tr -d '\r' | head -n1)
if [[ "$IS_USERSPACE" == "yes" ]]; then
    die "Phone is in userspace fastbootd! Select 'Reboot to bootloader' (not 'Enter fastboot') in Recovery!"
fi

PRODUCT=$("$FASTBOOT" getvar product 2>&1 | awk -F': ' '/product:/ {print $2}' | tr -d '\r' | head -n1)
if [[ "$PRODUCT" != "lamu" && "$PRODUCT" != "lamul" ]]; then
    die "Connected device product '$PRODUCT' does not match lamu or lamul!"
fi
ok "[ OK ] Product verified: $PRODUCT"

UNLOCKED=$("$FASTBOOT" getvar unlocked 2>&1 | awk -F': ' '/unlocked:/ {print $2}' | tr -d '\r' | head -n1)
if [[ "$UNLOCKED" != "yes" ]]; then
    die "Bootloader reports unlocked='$UNLOCKED'. Cannot flash stock images while locked!"
fi
ok "[ OK ] Bootloader unlocked verified: $UNLOCKED"

log "Flashing kernel, radio & co-processor partitions..."
"$FASTBOOT" flash boot_a "$FW_DIR/boot.img"
"$FASTBOOT" flash dtbo_a "$FW_DIR/dtbo.img"
"$FASTBOOT" flash vendor_boot_a "$FW_DIR/vendor_boot.img"
"$FASTBOOT" flash init_boot_a "$FW_DIR/init_boot.img"
"$FASTBOOT" flash logo_a "$FW_DIR/logo.img"
"$FASTBOOT" flash modem_a "$FW_DIR/modem.img"
"$FASTBOOT" flash spmfw_a "$FW_DIR/spmfw.img"
"$FASTBOOT" flash scp_a "$FW_DIR/scp.img"
"$FASTBOOT" flash sspm_a "$FW_DIR/sspm.img"
"$FASTBOOT" flash gz_a "$FW_DIR/gz.img"
"$FASTBOOT" flash tee_a "$FW_DIR/tee.img"

log "Flashing AVB vbmeta chain & elabel..."
"$FASTBOOT" flash vbmeta_a "$FW_DIR/vbmeta.img"
"$FASTBOOT" flash vbmeta_system_a "$FW_DIR/vbmeta_system.img"
"$FASTBOOT" flash vbmeta_vendor_a "$FW_DIR/vbmeta_vendor.img"
"$FASTBOOT" flash elabel "$FW_DIR/elabel.img"

log "Flashing super.img (1G sparse chunks)..."
"$FASTBOOT" erase super || true
"$FASTBOOT" oem ultraflash:super || true
"$FASTBOOT" flash -S 1G super "$FW_DIR/super.img"

log "Setting active slot A & wiping metadata/userdata..."
"$FASTBOOT" set_active a
"$FASTBOOT" erase metadata
"$FASTBOOT" erase userdata

ok ""
ok "=================================================================="
ok "  ALL DONE! Original preloader + all 17 stock partitions flashed!"
ok "  1. Run: sudo fastboot reboot"
ok "  2. Verify stock Android 15 boots cleanly to the welcome screen."
ok "  3. Enter Recovery -> 'Reboot to bootloader' -> run:"
ok "     sudo fastboot flashing lock"
ok "=================================================================="
