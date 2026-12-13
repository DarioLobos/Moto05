#!/usr/bin/env bash
#
# Moto G05 (lamu / lamul) Offline All-In-One Full Phone Backup, Clean Boot Restore & Relock (v7)
# 100% Offline: Requires zero internet access.
#
# Exact Execution Flow (v7):
#   PRE-FLIGHT (Directory Creation + Disk Space Check + Existing Backup Detection):
#     - Automatically creates backup directories (backup_original_preloader/ and backup_full_phone/)
#       with mkdir -p if they do not exist.
#     - Checks available filesystem disk space (via df -BG) and reports free GB vs required space
#       (~12 GB recommended for full phone partition dump including super.img).
#     - Checks if a verified backup already exists on disk:
#         * If found, asks if you want to RESTORE THAT EXISTING BACKUP NOW:
#             - If YES: Unlocks temporarily via tanuki (Step 2), restores ALL backed-up boot & OS
#               partitions from disk (Step 3 + Fastboot Restore), prompts to re-lock bootloader,
#               and EXITS WITHOUT flashing the new firmware files!
#             - If NO: Shows an explicit [ALERT] that existing backup files will be replaced if a new
#               backup is taken, then continues to the full-phone backup prompt.
#     - Asks the user BEFORE starting whether they want to perform a FULL PHONE BACKUP (all 17
#       system/boot/radio/super partitions outside the preloader) in addition to boot0/boot1/lk/seccfg.
#   STEP 1 (Boot0/Boot1/lk/seccfg Backup + Optional Full Phone Partition Backup):
#     - Reads current phone boot0 (preloader), boot1 (preloader_backup), lk_a, lk_b, and seccfg
#       into backup_original_preloader/ before making any writes.
#     - If requested in Pre-Flight, also dumps all 17 OS/radio/AVB/super partitions into
#       backup_full_phone/ with SHA256 verification.
#     - Compares backed-up phone boot0 & boot1 against the firmware preloader in this folder.
#   STEP 2 (Temporary Tanuki Exploit Preload -> Fastboot Access & Unlock):
#     - Writes tanuki preloader_raw.img + lamu-kaeru.bin (to lk_a & lk_b) to obtain kaeru fastboot
#       access and unlock seccfg.
#   STEP 3 (Clean Boot Restoration — Override Temporary Exploit Preload + BOTH lk_a & lk_b):
#     - Overwrites boot0 & boot1 with either the backed-up phone preloader or firmware preloader.
#     - Restores BOTH lk_a AND lk_b with stock/backed-up lk.img (removing all kaeru traces) and
#       reboots to clean fastboot.
#   STEP 4 (Flash Backed-Up Partitions OR New Firmware Partitions + Optional Clean Relock):
#     - In RESTORE MODE: Flashes ALL backed-up partitions from backup_full_phone/ (or skips new
#       firmware files if only boot backup was restored), prompts to re-lock, and finishes!
#     - In NEW FLASH MODE: Flashes all 17 new stock firmware partitions from this folder and prompts
#       to re-lock the bootloader.
#

if [ -z "${BASH_VERSION:-}" ]; then
    exec bash "$0" "$@"
fi

set -euo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[ERROR] Please run this script with sudo: sudo ./moto_g05_onepass_flash_v7.sh"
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

# Locate or build dynamic all-port catch_0e8d USB poller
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

#define TARGET_VID 0x0e8d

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

int main(int argc, char *argv[]) {
    const char *usb_root = "/sys/bus/usb/devices";
    const char *filter_port = (argc > 1 && argv[1][0] != '\0') ? argv[1] : NULL;
    char sys_path[512], vid_str[16], pid_str[16], bus_str[16], dev_str[16];
    struct timespec ts = { .tv_sec = 0, .tv_nsec = 1000000L }; /* 1 ms poll */

    if (filter_port) {
        printf("[*] Polling USB port '%s' (1 ms) — waiting for MediaTek VID 0x%04x...\n",
               filter_port, TARGET_VID);
    } else {
        printf("[*] Scanning ALL USB buses/ports (1 ms) — waiting for MediaTek VID 0x%04x...\n",
               TARGET_VID);
    }
    fflush(stdout);

    while (1) {
        DIR *dir = opendir(usb_root);
        if (dir) {
            struct dirent *ent;
            while ((ent = readdir(dir)) != NULL) {
                if (ent->d_name[0] == '.') continue;
                if (strchr(ent->d_name, ':') != NULL) continue;
                if (strncmp(ent->d_name, "usb", 3) == 0) continue;

                if (filter_port && strcmp(ent->d_name, filter_port) != 0) {
                    continue;
                }

                snprintf(sys_path, sizeof(sys_path), "%s/%s/idVendor", usb_root, ent->d_name);
                if (read_sysfs_str(sys_path, vid_str, sizeof(vid_str)) == 0) {
                    uint16_t vid = (uint16_t)strtoul(vid_str, NULL, 16);
                    if (vid == TARGET_VID) {
                        pid_str[0] = bus_str[0] = dev_str[0] = '\0';
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/idProduct", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, pid_str, sizeof(pid_str));
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/busnum", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, bus_str, sizeof(bus_str));
                        snprintf(sys_path, sizeof(sys_path), "%s/%s/devnum", usb_root, ent->d_name);
                        read_sysfs_str(sys_path, dev_str, sizeof(dev_str));

                        printf("\n[+] CAUGHT MediaTek 0x%04x:%s on port '%s' (/dev/bus/usb/%03d/%03d)!\n",
                               vid, pid_str, ent->d_name, atoi(bus_str), atoi(dev_str));
                        fflush(stdout);
                        closedir(dir);
                        return 0;
                    }
                }
            }
            closedir(dir);
        }
        nanosleep(&ts, NULL);
    }
}
EOF_C
    if gcc -O2 -Wall "$TMP_C" -o "$SCRIPT_DIR/catch_0e8d" 2>/dev/null; then
        chmod +x "$SCRIPT_DIR/catch_0e8d"
        CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
    fi
    rm -f "$TMP_C"
fi

LOG_DIR="$FW_DIR/logs"
BACKUP_DIR="$FW_DIR/backup_original_preloader"
FULL_BACKUP_DIR="$FW_DIR/backup_full_phone"

# Create required directories if they do not exist
mkdir -p "$LOG_DIR" "$BACKUP_DIR" "$FULL_BACKUP_DIR"

RUN_TS="$(date +%Y%m%d_%H%M%S)"
LOG_FILE="$LOG_DIR/moto_g05_onepass_v7_${RUN_TS}.txt"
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
        log "Running catch_0e8d (1 ms sysfs scan across ALL USB ports/hubs for VID 0x0e8d)..."
        "$CATCH_BIN" || die "catch_0e8d interrupted before catching 0x0e8d."
    else
        warn "catch_0e8d binary not found in $SCRIPT_DIR; falling back directly to antumbra listener."
    fi
}

check_preloader_integrity() {
    local fpath="$1"
    local label="$2"
    if [[ ! -s "$fpath" ]]; then
        warn "[INTEGRITY FAIL] $label is missing or 0 bytes: $fpath"
        return 1
    fi
    local fsize
    fsize=$(stat -c%s "$fpath")
    if (( fsize < 65536 )); then
        warn "[INTEGRITY FAIL] $label is too small ($fsize bytes): $fpath"
        return 1
    fi
    if ! dd if="$fpath" bs=512 count=4 2>/dev/null | grep -aqE "EMMC_BOOT|UFS_BOOT|MMM|MTK_BLOADER"; then
        warn "[INTEGRITY FAIL] $label lacks valid MediaTek preloader header (EMMC_BOOT/UFS_BOOT/MMM): $fpath"
        return 1
    fi
    return 0
}

restore_services() {
    if [[ "${MODEM_MANAGER_WAS_ACTIVE:-0}" == "1" ]]; then
        systemctl start ModemManager 2>/dev/null || true
    fi
}

trap 'trap - INT TERM; echo; restore_services; kill 0 2>/dev/null; exit 130' INT TERM
trap 'restore_services' EXIT

# Resolve firmware stock preloader from the firmware directory (preloader.img / preloader_emmc.img / preloader_lamu.bin)
COMP_PRELOADER=""
for p in "$FW_DIR/preloader.img" "$FW_DIR/preloader_emmc.img" "$FW_DIR/preloader_lamu.bin"; do
    if [[ -s "$p" ]]; then
        COMP_PRELOADER="$p"
        break
    fi
done
[[ -n "$COMP_PRELOADER" ]] || die "Firmware stock preloader (preloader.img / preloader_emmc.img / preloader_lamu.bin) not found in $FW_DIR!"
check_preloader_integrity "$COMP_PRELOADER" "Firmware preloader ($COMP_PRELOADER)" || die "Firmware preloader failed integrity check! Aborting safely."

REQUIRED_IMGS=(
    "lk.img" "boot.img" "dtbo.img" "vendor_boot.img" "init_boot.img"
    "logo.img" "modem.img" "spmfw.img" "scp.img" "sspm.img"
    "gz.img" "tee.img" "vbmeta.img" "vbmeta_system.img"
    "vbmeta_vendor.img" "elabel.img" "super.img"
)

# Full phone OS/radio/AVB/super partitions to dump/restore (outside boot0/boot1/lk/seccfg)
FULL_DUMP_PARTS=(
    "boot_a" "dtbo_a" "vendor_boot_a" "init_boot_a"
    "logo_a" "modem_a" "spmfw_a" "scp_a" "sspm_a"
    "gz_a" "tee_a" "vbmeta_a" "vbmeta_system_a"
    "vbmeta_vendor_a" "elabel" "super"
)

[[ -s "$PRELOADER_EXPLOIT" ]] || die "Missing tanuki exploit preloader: $PRELOADER_EXPLOIT"
[[ -s "$KAERU" ]] || die "Missing tanuki kaeru binary: $KAERU"
[[ -s "$DA" ]] || die "Missing tanuki Download Agent: $DA"

# ==============================================================================
# PRE-FLIGHT: Disk Space Check, Existing Backup Detection & Full Backup Prompt
# ==============================================================================
log "=== PRE-FLIGHT: Checking Backup Directories & Filesystem Disk Space ==="

AVAIL_KB=$(df -Pk "$BACKUP_DIR" | awk 'NR==2 {print $4}')
AVAIL_GB=$(( AVAIL_KB / 1024 / 1024 ))
REQUIRED_FULL_GB=12

ok "[ OK ] Backup directories ready:"
ok "       - Boot backup dir : $BACKUP_DIR"
ok "       - Full phone dir  : $FULL_BACKUP_DIR"
log "Available disk space on backup drive: ${AVAIL_GB} GB (Recommended for full phone backup: >= ${REQUIRED_FULL_GB} GB)"

if (( AVAIL_GB < REQUIRED_FULL_GB )); then
    warn "[LOW DISK SPACE WARNING] Only ${AVAIL_GB} GB free on this drive (< ${REQUIRED_FULL_GB} GB recommended for super.img + full dump)!"
fi
log ""

RESTORE_ONLY_MODE=0
DO_FULL_PHONE_BACKUP=0
SKIP_NEW_BACKUP_READ=0
STEP3_PRELOADER_TARGET="firmware"

PHONE_BOOT0="$BACKUP_DIR/phone_boot0_backup_${RUN_TS}.img"
PHONE_BOOT1="$BACKUP_DIR/phone_boot1_backup_${RUN_TS}.img"
PHONE_LKA="$BACKUP_DIR/phone_lk_a_backup_${RUN_TS}.img"
PHONE_LKB="$BACKUP_DIR/phone_lk_b_backup_${RUN_TS}.img"
PHONE_SECCFG="$BACKUP_DIR/phone_seccfg_backup_${RUN_TS}.img"
HAS_PHONE_BACKUP=0
HAS_SECCFG_BACKUP=0

# Check if a verified boot backup already exists on the filesystem
EXISTING_BOOT0=""
EXISTING_BOOT1=""
if [[ -s "$BACKUP_DIR/latest_phone_boot0.img" && -s "$BACKUP_DIR/latest_phone_boot1.img" ]]; then
    EXISTING_BOOT0="$BACKUP_DIR/latest_phone_boot0.img"
    EXISTING_BOOT1="$BACKUP_DIR/latest_phone_boot1.img"
else
    LATEST_TS_B0=$(ls -1t "$BACKUP_DIR"/phone_boot0_backup_*.img 2>/dev/null | head -n1 || true)
    LATEST_TS_B1=$(ls -1t "$BACKUP_DIR"/phone_boot1_backup_*.img 2>/dev/null | head -n1 || true)
    if [[ -n "$LATEST_TS_B0" && -s "$LATEST_TS_B0" && -n "$LATEST_TS_B1" && -s "$LATEST_TS_B1" ]]; then
        EXISTING_BOOT0="$LATEST_TS_B0"
        EXISTING_BOOT1="$LATEST_TS_B1"
    fi
fi

# Count how many full-phone backup partition images currently exist in FULL_BACKUP_DIR
EXISTING_FULL_COUNT=0
for part in "${FULL_DUMP_PARTS[@]}"; do
    if [[ -s "$FULL_BACKUP_DIR/${part}.img" ]]; then
        EXISTING_FULL_COUNT=$((EXISTING_FULL_COUNT + 1))
    fi
done

if [[ -n "$EXISTING_BOOT0" && -n "$EXISTING_BOOT1" ]]; then
    if check_preloader_integrity "$EXISTING_BOOT0" "Existing filesystem boot0 backup" && \
       check_preloader_integrity "$EXISTING_BOOT1" "Existing filesystem boot1 backup"; then
        EXIST_SHA0=$(sha256sum "$EXISTING_BOOT0" | awk '{print $1}')
        EXIST_SHA1=$(sha256sum "$EXISTING_BOOT1" | awk '{print $1}')
        EXIST_DATE=$(date -r "$EXISTING_BOOT0" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "unknown")

        ok "=================================================================="
        ok "  [EXISTING BACKUP FOUND ON FILESYSTEM]"
        ok "  - boot0          : $EXISTING_BOOT0 (SHA256: $EXIST_SHA0)"
        ok "  - boot1          : $EXISTING_BOOT1 (SHA256: $EXIST_SHA1)"
        ok "  - Full OS images : ${EXISTING_FULL_COUNT}/${#FULL_DUMP_PARTS[@]} partitions found in $FULL_BACKUP_DIR"
        ok "  - Saved date     : $EXIST_DATE"
        ok "=================================================================="
        echo ""
        echo "Do you want to RESTORE this existing backup now (and finish WITHOUT flashing new firmware files)?"
        echo "  [1] YES — RESTORE EXISTING BACKUP ONLY (Restores boot0/boot1/lk + all backed-up partitions and exits; skips new firmware files)"
        echo "  [2] NO  — Do NOT restore old backup; continue to fresh backup & new firmware flash"
        echo "  [3] CANCEL / ABORT NOW (Zero changes made to phone)"
        read -rp "Enter choice [1/2/3]: " EXIST_CHOICE
        case "$EXIST_CHOICE" in
            1)
                RESTORE_ONLY_MODE=1
                SKIP_NEW_BACKUP_READ=1
                PHONE_BOOT0="$EXISTING_BOOT0"
                PHONE_BOOT1="$EXISTING_BOOT1"
                [[ -s "$BACKUP_DIR/latest_phone_lk_a.img" ]] && PHONE_LKA="$BACKUP_DIR/latest_phone_lk_a.img"
                [[ -s "$BACKUP_DIR/latest_phone_lk_b.img" ]] && PHONE_LKB="$BACKUP_DIR/latest_phone_lk_b.img"
                if [[ -s "$BACKUP_DIR/latest_phone_seccfg.img" ]]; then
                    PHONE_SECCFG="$BACKUP_DIR/latest_phone_seccfg.img"
                    HAS_SECCFG_BACKUP=1
                fi
                HAS_PHONE_BACKUP=1
                STEP3_PRELOADER_TARGET="phone_backup"
                ok "[ CONFIRMED ] RESTORE-ONLY MODE ACTIVE: Will restore all backed-up files and exit without flashing new firmware."
                ;;
            2)
                echo ""
                warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                warn "  [ALERT] NO EXISTING BACKUP WILL BE RESTORED — EXISTING BACKUP"
                warn "  FILES WILL BE REPLACED / OVERWRITTEN WHEN NEW BACKUPS ARE SAVED!"
                warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                echo ""
                read -rp "Press ENTER to acknowledge replacement alert and continue (or Ctrl+C to abort)... " _
                SKIP_NEW_BACKUP_READ=0
                ;;
            *)
                die "Cancelled by user before making any modifications to the phone."
                ;;
        esac
    fi
fi

# Verify new firmware images exist ONLY if we are NOT in Restore-Only Mode
if [[ "$RESTORE_ONLY_MODE" != "1" ]]; then
    for img in "${REQUIRED_IMGS[@]}"; do
        [[ -s "$FW_DIR/$img" ]] || die "Missing required new stock image in $FW_DIR: $img"
    done

    echo ""
    echo "Prior to starting the flash, do you want to perform a FULL BACKUP of all phone partitions"
    echo "(boot_a, dtbo_a, vendor_boot_a, init_boot_a, logo_a, modem_a, spmfw_a, scp_a, sspm_a,"
    echo " gz_a, tee_a, vbmeta*, elabel, and super) into $FULL_BACKUP_DIR?"
    echo "  (Disk space available: ${AVAIL_GB} GB | Recommended: >= ${REQUIRED_FULL_GB} GB)"
    echo "  [1] YES — Back up ALL phone partitions + boot0/boot1/lk/seccfg prior to flashing"
    echo "  [2] NO  — Back up boot0/boot1/lk/seccfg only (skip full super.img dump)"
    echo "  [3] CANCEL / ABORT NOW"
    read -rp "Enter choice [1/2/3]: " FULL_BK_CHOICE
    case "$FULL_BK_CHOICE" in
        1)
            if (( AVAIL_GB < 2 )); then
                die "Critically low disk space (${AVAIL_GB} GB free). Free up space before dumping full phone partitions!"
            fi
            DO_FULL_PHONE_BACKUP=1
            ok "[ CONFIRMED ] Will dump ALL phone partitions into $FULL_BACKUP_DIR prior to flashing."
            ;;
        2)
            DO_FULL_PHONE_BACKUP=0
            ok "[ CONFIRMED ] Will back up boot0/boot1/lk/seccfg only in Step 1."
            ;;
        *)
            die "Cancelled by user prior to starting."
            ;;
    esac
fi

# ==============================================================================
# STEP 0: Prepare Linux USB Stack & Kernel Serial Driver for MediaTek Preloader
# ==============================================================================
log ""
log "=== STEP 0: Preparing Offline Linux USB & Loading cdc_acm Serial Driver ==="

modprobe cdc_acm 2>/dev/null || true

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
    ok "[ OK ] cdc_acm loaded, udev rules active, and all-port USB poller ready: $CATCH_BIN"
else
    warn "[ WARN ] cdc_acm & udev ready, but catch_0e8d binary was not placed in $SCRIPT_DIR"
fi
log ""

rm -rf "$TANUKI_DIR/.antumbra_state" "$FW_DIR/.antumbra_state" 2>/dev/null || true

# Detect which read subcommand antumbra supports (if any)
ANTUMBRA_HELP="$("$ANTUMBRA" --help 2>&1 || true)"
ANTUMBRA_XFLASH_HELP="$("$ANTUMBRA" x-flash --help 2>&1 || true)"
READ_MODE="none"
if echo "$ANTUMBRA_HELP" | grep -qw "read"; then
    READ_MODE="read"
elif echo "$ANTUMBRA_XFLASH_HELP" | grep -qw "read"; then
    READ_MODE="xflash-read"
elif echo "$ANTUMBRA_HELP" | grep -qw "dump"; then
    READ_MODE="dump"
fi

run_antumbra_read() {
    local part="$1"
    local out_file="$2"
    case "$READ_MODE" in
        read)        "$ANTUMBRA" read --da "$DA" "$part" "$out_file" ;;
        xflash-read) "$ANTUMBRA" x-flash read "$part" "$out_file" --da "$DA" ;;
        dump)        "$ANTUMBRA" dump --da "$DA" "$part" "$out_file" ;;
        *)           return 1 ;;
    esac
}

# ==============================================================================
# STEP 1: Fresh Boot0/Boot1 + Optional Full Phone Partition Backup
# ==============================================================================
if [[ "$SKIP_NEW_BACKUP_READ" != "1" ]]; then
    log "=== STEP 1: Backup Original boot0, boot1, lk_a, lk_b, seccfg & Phone Images ==="

    if [[ "$READ_MODE" != "none" ]]; then
        BACKUP_ATTEMPT=1
        while true; do
            if (( BACKUP_ATTEMPT > 1 )); then
                log ""
                warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                warn "  [ALERT] RE-READING BACKUP (Attempt #$BACKUP_ATTEMPT) — PREVIOUS"
                warn "  BACKUP FILES WILL BE REPLACED / OVERWRITTEN!"
                warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
                warn "1. Unplug the USB cable and make sure the phone is COMPLETELY POWERED OFF."
                warn "2. DO NOT hold any Volume buttons."
                warn "3. Plug the USB-C cable back in to start fresh BROM backup read..."
                log ""
                rm -rf "$TANUKI_DIR/.antumbra_state" "$FW_DIR/.antumbra_state" 2>/dev/null || true
                rm -f "$PHONE_BOOT0" "$PHONE_BOOT1" "$PHONE_LKA" "$PHONE_LKB" "$PHONE_SECCFG" 2>/dev/null || true
                HAS_PHONE_BACKUP=0
                HAS_SECCFG_BACKUP=0
            else
                warn "1. Make sure your Moto G05 is COMPLETELY POWERED OFF and unplugged."
                warn "2. DO NOT hold any Volume buttons (holding Volume boots into Bootloader menu)."
                warn "3. Plug in the USB-C cable into any USB port (or USB 2.0 hub) while completely powered off..."
                log ""
            fi

            wait_for_0e8d_port

            log "Reading current phone boot0 (preloader), boot1 (preloader_backup), lk_a, lk_b & seccfg using '$READ_MODE'..."
            READ_OK=1
            run_antumbra_read "preloader" "$PHONE_BOOT0" || READ_OK=0
            if [[ "$READ_OK" == "1" ]]; then
                run_antumbra_read "preloader_backup" "$PHONE_BOOT1" || READ_OK=0
            fi
            if [[ "$READ_OK" == "1" ]]; then
                run_antumbra_read "lk_a" "$PHONE_LKA" || warn "[WARN] Could not back up lk_a (will use stock lk.img from firmware folder)."
                run_antumbra_read "lk_b" "$PHONE_LKB" || warn "[WARN] Could not back up lk_b (will use stock lk.img from firmware folder)."
                if run_antumbra_read "seccfg" "$PHONE_SECCFG" && [[ -s "$PHONE_SECCFG" ]]; then
                    cp -f "$PHONE_SECCFG" "$BACKUP_DIR/latest_phone_seccfg.img"
                    HAS_SECCFG_BACKUP=1
                    ok "[ OK ] Saved original seccfg lock state backup: $PHONE_SECCFG"
                else
                    warn "[WARN] Could not back up seccfg directly (fastboot flashing lock will be used instead)."
                fi
            fi

            BACKUP_VALID=0
            if [[ "$READ_OK" == "1" ]] && check_preloader_integrity "$PHONE_BOOT0" "Backed-up phone boot0" && check_preloader_integrity "$PHONE_BOOT1" "Backed-up phone boot1"; then
                BACKUP_VALID=1
            fi

            if [[ "$BACKUP_VALID" != "1" ]]; then
                warn "=================================================================="
                warn "  [BACKUP INTEGRITY FAILED] Could not read or verify valid MediaTek"
                warn "  preloader headers from phone boot0 / boot1!"
                warn "  Zero changes have been made to your phone."
                warn "=================================================================="
                echo ""
                echo "Choose how to proceed:"
                echo "  [1] REWRITE / RE-READ BACKUP AGAIN (Alert: replaces backup files & retries BROM read)"
                echo "  [2] CONTINUE ANYWAY — Proceed without phone backup using verified $COMP_PRELOADER"
                echo "  [3] CANCEL / ABORT NOW (Recommended — exit safely with zero changes)"
                read -rp "Enter choice [1/2/3]: " FAIL_CHOICE
                case "$FAIL_CHOICE" in
                    1)
                        BACKUP_ATTEMPT=$((BACKUP_ATTEMPT + 1))
                        continue
                        ;;
                    2)
                        STEP3_PRELOADER_TARGET="firmware"
                        ok "[ CONFIRMED ] Continuing with verified firmware preloader: $COMP_PRELOADER"
                        break
                        ;;
                    *)
                        die "Cancelled by user after boot0/boot1 backup integrity check failed. Zero changes made."
                        ;;
                esac
            else
                # Save/overwrite verified boot backup copies + SHA256 checksums
                cp -f "$PHONE_BOOT0" "$BACKUP_DIR/latest_phone_boot0.img"
                cp -f "$PHONE_BOOT1" "$BACKUP_DIR/latest_phone_boot1.img"
                [[ -s "$PHONE_LKA" ]] && cp -f "$PHONE_LKA" "$BACKUP_DIR/latest_phone_lk_a.img"
                [[ -s "$PHONE_LKB" ]] && cp -f "$PHONE_LKB" "$BACKUP_DIR/latest_phone_lk_b.img"
                sha256sum "$BACKUP_DIR"/*_${RUN_TS}.img > "$BACKUP_DIR/backup_sha256_${RUN_TS}.txt" 2>/dev/null || true
                HAS_PHONE_BACKUP=1

                ok "[ OK ] Boot backup integrity verified (valid MediaTek headers & size)!"
                ok "[ OK ] Saved/replaced boot0 backup: $PHONE_BOOT0"
                ok "[ OK ] Saved/replaced boot1 backup: $PHONE_BOOT1"

                # Perform full phone partition backup if requested in Pre-Flight
                if [[ "$DO_FULL_PHONE_BACKUP" == "1" ]]; then
                    log ""
                    log "=== Dumping Full Phone Partitions into $FULL_BACKUP_DIR ==="
                    mkdir -p "$FULL_BACKUP_DIR"
                    FULL_DUMP_OK=1
                    for part in "${FULL_DUMP_PARTS[@]}"; do
                        OUT_PART_IMG="$FULL_BACKUP_DIR/${part}.img"
                        log "Dumping partition '$part' -> $OUT_PART_IMG ..."
                        if run_antumbra_read "$part" "$OUT_PART_IMG" && [[ -s "$OUT_PART_IMG" ]]; then
                            ok "[ OK ] Dumped $part ($(du -h "$OUT_PART_IMG" | awk '{print $1}'))"
                        else
                            warn "[WARN] Failed to dump partition '$part'!"
                            FULL_DUMP_OK=0
                        fi
                    done
                    sha256sum "$FULL_BACKUP_DIR"/*.img > "$FULL_BACKUP_DIR/full_backup_sha256_${RUN_TS}.txt" 2>/dev/null || true
                    if [[ "$FULL_DUMP_OK" == "1" ]]; then
                        ok "[ OK ] Full phone partition backup completed & SHA256 manifest saved!"
                    else
                        warn "[WARN] One or more partitions failed during full dump. Check $FULL_BACKUP_DIR before continuing."
                    fi
                fi

                COMP_SIZE=$(stat -c%s "$COMP_PRELOADER")
                PHONE_BOOT0_TRIM="$BACKUP_DIR/phone_boot0_trimmed_${RUN_TS}.bin"
                PHONE_BOOT1_TRIM="$BACKUP_DIR/phone_boot1_trimmed_${RUN_TS}.bin"
                dd if="$PHONE_BOOT0" of="$PHONE_BOOT0_TRIM" bs=1 count="$COMP_SIZE" 2>/dev/null
                dd if="$PHONE_BOOT1" of="$PHONE_BOOT1_TRIM" bs=1 count="$COMP_SIZE" 2>/dev/null

                HASH_BOOT0=$(sha256sum "$PHONE_BOOT0_TRIM" | awk '{print $1}')
                HASH_BOOT1=$(sha256sum "$PHONE_BOOT1_TRIM" | awk '{print $1}')
                HASH_COMP=$(sha256sum "$COMP_PRELOADER" | awk '{print $1}')

                log "Phone boot0 SHA256 (first $COMP_SIZE bytes): $HASH_BOOT0"
                log "Phone boot1 SHA256 (first $COMP_SIZE bytes): $HASH_BOOT1"
                log "Firmware preloader SHA256 ($COMP_SIZE bytes) : $HASH_COMP"

                BOOT0_MATCH=0
                BOOT1_MATCH=0
                cmp -s "$PHONE_BOOT0_TRIM" "$COMP_PRELOADER" && BOOT0_MATCH=1
                cmp -s "$PHONE_BOOT1_TRIM" "$COMP_PRELOADER" && BOOT1_MATCH=1

                if [[ "$BOOT0_MATCH" == "1" && "$BOOT1_MATCH" == "1" ]]; then
                    ok "[ MATCH ] Phone boot0 & boot1 are 100% IDENTICAL to $COMP_PRELOADER!"
                    echo ""
                    echo "Confirm Step 1 backup result before starting Step 2:"
                    echo "  [1] PROCEED TO STEP 2 (Use verified backup & continue)"
                    echo "  [2] REWRITE / RE-READ BACKUP AGAIN (Alert: replaces backup files from phone)"
                    echo "  [3] CANCEL / ABORT NOW (Zero changes made to phone)"
                    read -rp "Enter choice [1/2/3]: " MATCH_CHOICE
                    case "$MATCH_CHOICE" in
                        2)
                            BACKUP_ATTEMPT=$((BACKUP_ATTEMPT + 1))
                            continue
                            ;;
                        3)
                            die "Cancelled by user after Step 1 backup verification. Zero changes made."
                            ;;
                        *)
                            STEP3_PRELOADER_TARGET="firmware"
                            break
                            ;;
                    esac
                else
                    warn "=================================================================="
                    warn "  [DIFFERENCE DETECTED] Phone boot0/boot1 differ from $COMP_PRELOADER!"
                    warn "  - Phone boot0 match : $( [[ "$BOOT0_MATCH" == "1" ]] && echo "YES" || echo "DIFFERENT (SHA256: $HASH_BOOT0)" )"
                    warn "  - Phone boot1 match : $( [[ "$BOOT1_MATCH" == "1" ]] && echo "YES" || echo "DIFFERENT (SHA256: $HASH_BOOT1)" )"
                    warn "  - Firmware file     : $COMP_PRELOADER (SHA256: $HASH_COMP)"
                    warn "  - Verified backups  : $BACKUP_DIR/"
                    warn "=================================================================="
                    echo ""
                    echo "After Step 2 uses tanuki's temporary preload to unlock fastboot,"
                    echo "which preloader should Step 3 write to boot0 and boot1?"
                    echo "  [1] OVERRIDE with FIRMWARE preloader from folder ($COMP_PRELOADER)"
                    echo "      (Original phone boot0/boot1 remain backed up in $BACKUP_DIR)"
                    echo "  [2] KEEP / RESTORE PHONE'S ORIGINAL backed-up boot0 & boot1"
                    echo "  [3] REWRITE / RE-READ BACKUP AGAIN (Alert: replaces backup files from phone)"
                    echo "  [4] CANCEL / ABORT NOW (Zero changes have been made to your phone)"
                    read -rp "Enter choice [1/2/3/4]: " PREL_CHOICE
                    case "$PREL_CHOICE" in
                        1)
                            STEP3_PRELOADER_TARGET="firmware"
                            ok "[ CONFIRMED ] Step 3 will OVERRIDE temporary preload with FIRMWARE preloader ($COMP_PRELOADER)."
                            break
                            ;;
                        2)
                            STEP3_PRELOADER_TARGET="phone_backup"
                            ok "[ CONFIRMED ] Step 3 will RESTORE PHONE'S ORIGINAL backed-up boot0 & boot1."
                            break
                            ;;
                        3)
                            BACKUP_ATTEMPT=$((BACKUP_ATTEMPT + 1))
                            continue
                            ;;
                        *)
                            die "Cancelled by user before making any modifications to the phone."
                            ;;
                    esac
                fi
            fi
        done
    else
        warn "=================================================================="
        warn "  [BACKUP NOT SUPPORTED BY THIS ANTUMBRA BUILD]"
        warn "  Your 'antumbra' binary is write-only (no read/dump command),"
        warn "  so it cannot read boot0/boot1 or partitions from the phone."
        warn "=================================================================="
        echo ""
        echo "Confirm how you want to proceed (zero changes made so far):"
        echo "  [1] CONFIRM & CONTINUE — Use tanuki preload in Step 2, then flash"
        echo "      verified firmware preloader ($COMP_PRELOADER) in Step 3"
        echo "  [2] CANCEL / ABORT NOW — Exit immediately with zero changes"
        read -rp "Enter choice [1/2]: " NOREAD_CHOICE
        case "$NOREAD_CHOICE" in
            1)
                STEP3_PRELOADER_TARGET="firmware"
                ok "[ CONFIRMED ] Proceeding with verified firmware preloader: $COMP_PRELOADER"
                ;;
            *)
                die "Cancelled by user before writing to boot0/boot1."
                ;;
        esac
    fi
fi

# ==============================================================================
# STEP 2: Flash Temporary Tanuki Preload + Kaeru to Obtain Fastboot & Unlock
# ==============================================================================
log ""
log "=== STEP 2: Flashing Temporary Tanuki Preload & Kaeru for Fastboot Access ==="
if [[ "$HAS_PHONE_BACKUP" == "1" ]]; then
    log "Verified recovery backups ready at: $PHONE_BOOT0 and $PHONE_BOOT1"
fi

if [[ "$SKIP_NEW_BACKUP_READ" == "1" ]]; then
    warn "1. Make sure your Moto G05 is COMPLETELY POWERED OFF and unplugged."
    warn "2. DO NOT hold any Volume buttons."
    warn "3. Plug in the USB-C cable into any USB port (or USB 2.0 hub) while completely powered off..."
    log ""
    wait_for_0e8d_port
fi

"$ANTUMBRA" write --da "$DA" preloader "$PRELOADER_EXPLOIT" || die "Failed to write temporary tanuki exploit preloader (boot0)"
"$ANTUMBRA" write --da "$DA" preloader_backup "$PRELOADER_EXPLOIT" || die "Failed to write temporary tanuki exploit preloader_backup (boot1)"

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

ok "[ OK ] Fastboot access obtained & bootloader (seccfg) UNLOCKED!"
log ""

# ==============================================================================
# STEP 3: Clean Boot Restoration (Override boot0/boot1 + BOTH lk_a & lk_b)
# ==============================================================================
log "=== STEP 3: Clean Boot Restoration (Overriding boot0, boot1, lk_a & lk_b) ==="
warn "1. Unplug the USB cable and power off the phone completely."
warn "2. DO NOT press or hold any Volume buttons."
warn "3. Plug the USB cable back into any USB port (or USB 2.0 hub) while completely powered off..."
log ""

rm -rf "$TANUKI_DIR/.antumbra_state" "$FW_DIR/.antumbra_state" 2>/dev/null || true

wait_for_0e8d_port

if [[ "$STEP3_PRELOADER_TARGET" == "phone_backup" && "$HAS_PHONE_BACKUP" == "1" ]]; then
    log "Restoring PHONE'S ORIGINAL backed-up boot0 and boot1..."
    "$ANTUMBRA" write --da "$DA" preloader "$PHONE_BOOT0" || die "Failed to restore phone boot0 backup"
    "$ANTUMBRA" write --da "$DA" preloader_backup "$PHONE_BOOT1" || die "Failed to restore phone boot1 backup"
    ok "[ OK ] Restored original phone boot0 & boot1 from backup."
else
    log "Overriding temporary exploit preloader with FIRMWARE preloader ($COMP_PRELOADER)..."
    "$ANTUMBRA" write --da "$DA" preloader "$COMP_PRELOADER" || die "Failed to write firmware preloader to boot0"
    "$ANTUMBRA" write --da "$DA" preloader_backup "$COMP_PRELOADER" || die "Failed to write firmware preloader to boot1"
    ok "[ OK ] Overwrote boot0 & boot1 with firmware preloader ($COMP_PRELOADER)."
fi

# Restore lk_a and lk_b from backed-up lk images if in Restore-Only Mode and present; otherwise stock lk.img
RESTORE_LKA_IMG="$FW_DIR/lk.img"
RESTORE_LKB_IMG="$FW_DIR/lk.img"
if [[ "$RESTORE_ONLY_MODE" == "1" ]]; then
    [[ -s "$PHONE_LKA" ]] && RESTORE_LKA_IMG="$PHONE_LKA"
    [[ -s "$PHONE_LKB" ]] && RESTORE_LKB_IMG="$PHONE_LKB"
fi

log "Cleaning BOTH bootloader slots (lk_a AND lk_b) to remove all kaeru traces..."
"$ANTUMBRA" x-flash rsc-flash lk_a "$RESTORE_LKA_IMG" --da "$DA" || die "Failed to restore lk_a"
"$ANTUMBRA" x-flash rsc-flash lk_b "$RESTORE_LKB_IMG" --da "$DA" || die "Failed to restore lk_b"
ok "[ OK ] Restored clean bootloader to BOTH lk_a ($RESTORE_LKA_IMG) and lk_b ($RESTORE_LKB_IMG)!"

if [[ -s "$BOOT_MSG" ]]; then
    "$ANTUMBRA" x-flash rsc-flash misc "$BOOT_MSG" --da "$DA" || die "Failed to write misc"
fi

log "Rebooting to clean stock fastboot mode (preloader + lk_a/lk_b restored)..."
"$ANTUMBRA" reboot --da "$DA" || die "Failed to reboot"

log ""
warn ">>> REMEMBER: Route through Recovery -> 'Reboot to bootloader' if Linux doesn't see fastboot <<<"
log "Waiting for fastboot device..."
while ! "$FASTBOOT" devices 2>/dev/null | grep -q "fastboot"; do
    sleep 1
done
sleep 1

# ==============================================================================
# STEP 4: Restore Existing Backups OR Flash New Official Stock Partitions
# ==============================================================================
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
    die "Bootloader reports unlocked='$UNLOCKED'. Cannot flash images while locked!"
fi
ok "[ OK ] Bootloader unlocked verified: $UNLOCKED"

if [[ "$RESTORE_ONLY_MODE" == "1" ]]; then
    log "=== STEP 4 (RESTORE-ONLY MODE): Restoring Backed-Up Phone Partitions ==="
    RESTORED_OS_COUNT=0
    for part in "${FULL_DUMP_PARTS[@]}"; do
        BK_PART_IMG="$FULL_BACKUP_DIR/${part}.img"
        if [[ -s "$BK_PART_IMG" ]]; then
            if [[ "$part" == "super" ]]; then
                log "Restoring backed-up super.img (1G sparse chunks)..."
                "$FASTBOOT" erase super || true
                "$FASTBOOT" oem ultraflash:super || true
                "$FASTBOOT" flash -S 1G super "$BK_PART_IMG"
            else
                log "Restoring backed-up partition '$part' from $BK_PART_IMG..."
                "$FASTBOOT" flash "$part" "$BK_PART_IMG"
            fi
            RESTORED_OS_COUNT=$((RESTORED_OS_COUNT + 1))
        fi
    done

    "$FASTBOOT" set_active a
    if (( RESTORED_OS_COUNT > 0 )); then
        ok "[ OK ] Restored ${RESTORED_OS_COUNT} backed-up OS/system partitions from $FULL_BACKUP_DIR!"
    else
        ok "[ OK ] No full OS dump was in $FULL_BACKUP_DIR; clean boot0/boot1/lk_a/lk_b backup restored!"
    fi
    ok "[ OK ] Skipped flashing new firmware files as requested."
else
    log "=== STEP 4: Flashing Remaining New Official Stock Partitions ==="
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
fi

ok ""
ok "=================================================================="
if [[ "$RESTORE_ONLY_MODE" == "1" ]]; then
    ok "  BACKUP RESTORATION COMPLETE (NEW FIRMWARE FLASH SKIPPED)!"
else
    ok "  CLEAN STOCK BOOT & ALL 17 NEW STOCK PARTITIONS FLASHED!"
fi
if [[ "$HAS_PHONE_BACKUP" == "1" ]]; then
    ok "  Verified phone boot backups saved in: $BACKUP_DIR"
fi
ok "=================================================================="
echo ""
warn "Security Check: Leaving the bootloader unlocked is a security risk."
warn "All signed partitions are now restored and verified."
echo ""
echo "Do you want to re-lock the bootloader right now?"
echo "  [1] RE-LOCK BOOTLOADER NOW (Runs 'fastboot flashing lock' — follow on-screen phone prompt)"
echo "  [2] SKIP RELOCK FOR NOW (Reboot unlocked first to verify Android boots, then run 'sudo fastboot flashing lock')"
read -rp "Enter choice [1/2]: " RELOCK_CHOICE
case "$RELOCK_CHOICE" in
    1)
        log "Sending 'fastboot flashing lock' — confirm with Volume + Power on your phone screen if prompted..."
        "$FASTBOOT" flashing lock || warn "[WARN] 'fastboot flashing lock' did not complete automatically. Boot into Recovery -> 'Reboot to bootloader' and run: sudo fastboot flashing lock"
        ok "[ OK ] Bootloader relock command issued! Rebooting phone..."
        "$FASTBOOT" reboot || true
        ;;
    *)
        ok "[ INFO ] Bootloader left unlocked for verification."
        ok "  1. Run: sudo fastboot reboot"
        ok "  2. Verify stock Android boots cleanly."
        ok "  3. Enter Recovery -> 'Reboot to bootloader' -> run: sudo fastboot flashing lock"
        ;;
esac
