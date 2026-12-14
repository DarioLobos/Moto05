#!/usr/bin/env bash
# ==============================================================================
# moto_g05_onepass_flash_v9.sh
# Unified Pre-Flight Backup, Verification & Safe Flash Tool for Moto G05 (XT2523-2)
#
# ==============================================================================
# SYSTEM REQUIREMENTS & DIRECTORY ARCHITECTURE
# ==============================================================================
# 1. Host Linux Tools (must be installed and available in $PATH):
#      - bash, sudo, coreutils (dd, sha256sum, stat, sync), grep, awk
#      - fastboot & adb (e.g., sudo apt install android-sdk-platform-tools)
#      - gcc (optional: only needed if compiling catch_0e8d.c automatically)
#
# 2. Required Dual-Antumbra Directory Layout (CRITICAL — DO NOT MERGE):
#      Why two antumbra binaries?
#      - The legacy antumbra bundled inside tanuki/bin/ unlocks the bootloader
#        via preloader_raw + lamu-kaeru, but lacks full readback support or uses
#        legacy flag conventions.
#      - Your new antumbra (v2.0.0+) supports full DA readback (`upload`) and
#        clean DA partition writing (`download` + `x-flash rsc-flash`).
#
#      Place files strictly as follows:
#      [A] Flash & Firmware Folder ($SCRIPT_DIR — where this script lives):
#          - moto_g05_onepass_flash_v9.sh
#          - antumbra                  <-- NEW v2.0.0+ binary (Step 1 & Step 3)
#          - catch_0e8d (or catch_0e8d.c)
#          - All 18 stock firmware files:
#              preloader_raw.img (or preloader_emmc.img / preloader.img),
#              lk.img, boot.img, vendor_boot.img, init_boot.img, dtbo.img,
#              vbmeta.img, vbmeta_system.img, vbmeta_vendor.img, md1img.img,
#              spmfw.img, scp.img, sspm.img, dpm.img, mcupm.img, gz.img,
#              tee.img, super.img
#
#      [B] Tanuki Exploit Folder ($TANUKI_DIR — e.g., ./tanuki or ../tanuki):
#          - tanuki/bin/antumbra       <-- ORIGINAL tanuki binary (Step 2 ONLY)
#          - tanuki/bin/DA_BR.bin
#          - tanuki/bin/preloader_raw.img
#          - tanuki/bin/lamu-kaeru.bin
#          - tanuki/bin/boot-bootloader.bin
#
# ==============================================================================
# WORKFLOW OVERVIEW
# ==============================================================================
#   PRE-FLIGHT : Validates directories, dual-antumbra binaries, fastboot in $PATH,
#                disk space (>= 12 GB if full dump selected), and checks existing
#                backups (offering a direct Restore-Only mode if backups exist).
#   STEP 1     : Connects in BROM/Preloader mode and uses NEW $SCRIPT_DIR/antumbra
#                (`upload --da ...`) to dump boot0 (preloader), boot1
#                (preloader_backup), lk_a, lk_b, seccfg, and optionally all 16
#                OS/radio/AVB/super partitions. Compares boot0/boot1 against your
#                firmware preloader and asks confirmation before writing anything.
#   STEP 2     : Uses ORIGINAL $TANUKI_DIR/bin/antumbra to inject preloader_raw.img
#                and lamu-kaeru.bin, enter kaeru fastboot, and unlock seccfg.
#   STEP 3     : Uses NEW $SCRIPT_DIR/antumbra (`download --da ...` & `x-flash
#                rsc-flash --da ...`) to restore clean boot0, boot1, lk_a, and
#                lk_b (erasing all kaeru traces), then reboots to stock fastboot.
#   STEP 4     : Uses Linux `fastboot` ($PATH) to flash all 16 stock firmware
#                partitions (or your backed-up partitions), prompts for optional
#                bootloader relock, and asks whether to reboot (`fastboot reboot`).
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# ------------------------------------------------------------------------------
# 1. LOCATE TANUKI DIRECTORY & DUAL ANTUMBRA BINARIES
# ------------------------------------------------------------------------------
TANUKI_DIR=""
for candidate in "$SCRIPT_DIR/tanuki" "$SCRIPT_DIR/../tanuki" "$HOME/Downloads/tanuki" "$HOME/tanuki"; do
    if [[ -d "$candidate/bin" ]]; then
        TANUKI_DIR="$(cd "$candidate" && pwd)"
        break
    fi
done

if [[ -z "$TANUKI_DIR" ]]; then
    log_err "Could not find tanuki/bin directory."
    log_err "Place the extracted tanuki folder at $SCRIPT_DIR/tanuki or $SCRIPT_DIR/../tanuki"
    exit 1
fi

ANTUMBRA_NEW="$SCRIPT_DIR/antumbra"
ANTUMBRA_TANUKI="$TANUKI_DIR/bin/antumbra"
DA_FILE="$TANUKI_DIR/bin/DA_BR.bin"
TANUKI_PRELOADER="$TANUKI_DIR/bin/preloader_raw.img"
TANUKI_KAERU="$TANUKI_DIR/bin/lamu-kaeru.bin"
TANUKI_BOOT_BL="$TANUKI_DIR/bin/boot-bootloader.bin"

if [[ ! -x "$ANTUMBRA_NEW" ]]; then
    if [[ -f "$ANTUMBRA_NEW" ]]; then
        chmod +x "$ANTUMBRA_NEW"
    else
        log_err "New antumbra binary not found at: $ANTUMBRA_NEW"
        log_err "Copy your v2.0.0+ antumbra binary into $SCRIPT_DIR/antumbra and chmod +x it."
        exit 1
    fi
fi

if [[ ! -x "$ANTUMBRA_TANUKI" ]]; then
    if [[ -f "$ANTUMBRA_TANUKI" ]]; then
        chmod +x "$ANTUMBRA_TANUKI"
    else
        log_err "Original tanuki antumbra binary not found at: $ANTUMBRA_TANUKI"
        exit 1
    fi
fi

for req_tanuki in "$DA_FILE" "$TANUKI_PRELOADER" "$TANUKI_KAERU"; do
    if [[ ! -f "$req_tanuki" ]]; then
        log_err "Missing required tanuki payload: $req_tanuki"
        exit 1
    fi
done

# Fastboot resolution (prefer Linux $PATH)
if command -v fastboot >/dev/null 2>&1; then
    FASTBOOT_BIN="$(command -v fastboot)"
elif [[ -x "$TANUKI_DIR/bin/fastboot" ]]; then
    FASTBOOT_BIN="$TANUKI_DIR/bin/fastboot"
    log_warn "System fastboot not in \$PATH; falling back to $FASTBOOT_BIN"
else
    log_err "fastboot not found in Linux \$PATH or $TANUKI_DIR/bin/fastboot."
    log_err "Install it via: sudo apt install android-sdk-platform-tools"
    exit 1
fi

# ------------------------------------------------------------------------------
# 2. PRE-FLIGHT CHECKS & FIRMWARE VERIFICATION
# ------------------------------------------------------------------------------
echo -e "${BOLD}======================================================================${NC}"
echo -e "${BOLD}  Moto G05 (lamu / XT2523-2) Unified Backup & Flash Tool (v9)${NC}"
echo -e "${BOLD}======================================================================${NC}"
log_info "Flash Dir      : $SCRIPT_DIR"
log_info "New Antumbra   : $ANTUMBRA_NEW (Step 1 Read & Step 3 Clean Restore)"
log_info "Tanuki Dir     : $TANUKI_DIR"
log_info "Tanuki Antumbra: $ANTUMBRA_TANUKI (Step 2 Boot Unlock Exploit)"
log_info "Fastboot       : $FASTBOOT_BIN"

# Locate stock firmware preloader
FW_PRELOADER=""
for pl_name in "preloader_raw.img" "preloader_emmc.img" "preloader_lamu.bin" "preloader.img"; do
    if [[ -f "$SCRIPT_DIR/$pl_name" ]]; then
        FW_PRELOADER="$SCRIPT_DIR/$pl_name"
        break
    fi
done

if [[ -z "$FW_PRELOADER" ]]; then
    log_err "No stock firmware preloader found in $SCRIPT_DIR (checked preloader_raw.img, preloader_emmc.img, preloader_lamu.bin, preloader.img)."
    exit 1
fi
log_ok "Stock Preloader: $FW_PRELOADER"

# Verify 17 stock partition images (lk.img + 16 OS/radio/AVB/super images)
REQUIRED_IMGS=(
    "lk.img"
    "boot.img"
    "vendor_boot.img"
    "init_boot.img"
    "dtbo.img"
    "vbmeta.img"
    "vbmeta_system.img"
    "vbmeta_vendor.img"
    "md1img.img"
    "spmfw.img"
    "scp.img"
    "sspm.img"
    "dpm.img"
    "mcupm.img"
    "gz.img"
    "tee.img"
    "super.img"
)

# The 16 partitions outside preloader & lk
OS_PARTITIONS=(
    "boot"
    "vendor_boot"
    "init_boot"
    "dtbo"
    "vbmeta"
    "vbmeta_system"
    "vbmeta_vendor"
    "md1img"
    "spmfw"
    "scp"
    "sspm"
    "dpm"
    "mcupm"
    "gz"
    "tee"
    "super"
)

MISSING_IMGS=0
for img in "${REQUIRED_IMGS[@]}"; do
    if [[ ! -f "$SCRIPT_DIR/$img" ]]; then
        log_err "Missing firmware image: $SCRIPT_DIR/$img"
        MISSING_IMGS=1
    fi
done
if [[ "$MISSING_IMGS" -ne 0 ]]; then
    log_err "Ensure all 18 firmware files are placed in $SCRIPT_DIR before running."
    exit 1
fi
log_ok "All 17 stock partition images + preloader verified in $SCRIPT_DIR."

# Optional USB handshake helper (catch_0e8d)
CATCH_BIN=""
if [[ -x "$SCRIPT_DIR/catch_0e8d" ]]; then
    CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
elif [[ -f "$SCRIPT_DIR/catch_0e8d.c" ]] && command -v gcc >/dev/null 2>&1; then
    log_info "Compiling catch_0e8d.c..."
    gcc -O2 "$SCRIPT_DIR/catch_0e8d.c" -o "$SCRIPT_DIR/catch_0e8d" && CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
fi

wait_for_brom() {
    local prompt_msg="$1"
    echo ""
    echo -e "${YELLOW}${BOLD}>>> ACTION REQUIRED: ${prompt_msg}${NC}"
    echo "    1. Power off the Moto G05 completely (hold Power 15s if needed)."
    echo "    2. Hold Vol+ and Vol- together, then connect USB-C cable (use a direct USB-A port or USB 2.0 hub)."
    if [[ -n "$CATCH_BIN" ]]; then
        log_info "Running catch_0e8d to catch MediaTek 0x0e8d handshake..."
        sudo "$CATCH_BIN" || true
    else
        read -rp "    Press [ENTER] immediately as you plug in the phone..."
    fi
}

# ------------------------------------------------------------------------------
# 3. ANTUMBRA v2.0.0 VERIFIED WRAPPERS (FROM --help SCREENSHOTS)
# ------------------------------------------------------------------------------
# Confirmed syntax from ./antumbra upload --help:
#   antumbra upload [OPTIONS] <PARTITION> <OUTPUT_FILE>
#   with -d, --da <DA_FILE>
antumbra_read_part() {
    local part="$1"
    local out_file="$2"
    log_info "Reading partition '${part}' -> $(basename "$out_file") ..."
    sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "$part" "$out_file"
}

# Confirmed syntax from ./antumbra download --help:
#   antumbra download [OPTIONS] <PARTITION> <FILE>
#   with -d, --da <DA_FILE>
antumbra_write_part() {
    local part="$1"
    local in_file="$2"
    log_info "Writing $(basename "$in_file") -> partition '${part}' ..."
    sudo "$ANTUMBRA_NEW" download --da "$DA_FILE" "$part" "$in_file"
}

# Confirmed subcommand from ./antumbra x-flash --help:
#   antumbra x-flash [OPTIONS] rsc-flash ...
antumbra_rsc_flash() {
    local part="$1"
    local in_file="$2"
    log_info "Flashing signed resource $(basename "$in_file") -> '${part}' ..."
    if ! sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"; then
        log_warn "v2.0.0 x-flash rsc-flash returned non-zero; trying tanuki antumbra fallback..."
        sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"
    fi
}

# ------------------------------------------------------------------------------
# 4. BACKUP DIRECTORY SETUP & EXISTING BACKUP CHECK
# ------------------------------------------------------------------------------
BOOT_BACKUP_DIR="$SCRIPT_DIR/backup_original_preloader"
FULL_BACKUP_DIR="$SCRIPT_DIR/backup_full_phone"
mkdir -p "$BOOT_BACKUP_DIR" "$FULL_BACKUP_DIR"

RESTORE_ONLY_MODE=0
if [[ -s "$BOOT_BACKUP_DIR/boot0.bin" && -s "$BOOT_BACKUP_DIR/boot1.bin" && -s "$BOOT_BACKUP_DIR/lk_a.bin" ]]; then
    echo ""
    log_warn "Existing verified boot backups detected in: $BOOT_BACKUP_DIR"
    ls -lh "$BOOT_BACKUP_DIR"
    echo ""
    echo "Choose how to proceed:"
    echo "  [1] Normal Full Run: Re-backup current phone state (Step 1) and flash stock firmware (Steps 2-4)."
    echo "  [2] Restore Existing Backup: Skip Step 1 backup and restore your saved backup images instead of new firmware."
    read -rp "Select [1 or 2, default=1]: " PRE_CHOICE
    if [[ "${PRE_CHOICE:-1}" == "2" ]]; then
        RESTORE_ONLY_MODE=1
        log_ok "Restore-Only Mode enabled. Will restore saved backups after unlocking."
    fi
fi

DO_FULL_OS_DUMP=0
if [[ "$RESTORE_ONLY_MODE" -eq 0 ]]; then
    echo ""
    echo "Step 1 Backup Scope:"
    echo "  [1] Essential Boot & Security Backup ONLY (boot0, boot1, lk_a, lk_b, seccfg — ~32 MB, fast)"
    echo "  [2] Full Phone Backup (Boot/Security + all 16 OS/radio/AVB/super partitions — requires >= 12 GB free)"
    read -rp "Select [1 or 2, default=1]: " DUMP_CHOICE
    if [[ "${DUMP_CHOICE:-1}" == "2" ]]; then
        AVAIL_KB=$(df -Pk "$FULL_BACKUP_DIR" | awk 'NR==2 {print $4}')
        AVAIL_GB=$((AVAIL_KB / 1024 / 1024))
        if [[ "$AVAIL_GB" -lt 12 ]]; then
            log_err "Insufficient free disk space (${AVAIL_GB} GB available, 12 GB required for full dump)."
            exit 1
        fi
        DO_FULL_OS_DUMP=1
        log_ok "Full OS backup selected (${AVAIL_GB} GB free)."
    fi
fi

# ------------------------------------------------------------------------------
# 5. STEP 1: READ & VERIFY PHONE BACKUPS (NEW ANTUMBRA v2.0.0)
# ------------------------------------------------------------------------------
if [[ "$RESTORE_ONLY_MODE" -eq 0 ]]; then
    echo ""
    echo -e "${BOLD}--- STEP 1: Reading Original Bootloaders & Partitions (New Antumbra) ---${NC}"
    wait_for_brom "Connect Moto G05 in BROM/Preloader mode for Step 1 Backup"

    antumbra_read_part "preloader"        "$BOOT_BACKUP_DIR/boot0.bin"
    antumbra_read_part "preloader_backup" "$BOOT_BACKUP_DIR/boot1.bin"
    antumbra_read_part "lk_a"             "$BOOT_BACKUP_DIR/lk_a.bin"
    antumbra_read_part "lk_b"             "$BOOT_BACKUP_DIR/lk_b.bin"
    antumbra_read_part "seccfg"           "$BOOT_BACKUP_DIR/seccfg.bin"

    # Integrity verification (>= 64 KB)
    for bfile in boot0.bin boot1.bin lk_a.bin lk_b.bin; do
        FSIZE=$(stat -c%s "$BOOT_BACKUP_DIR/$bfile" 2>/dev/null || echo 0)
        if [[ "$FSIZE" -lt 65536 ]]; then
            log_err "Backup file $bfile is too small (${FSIZE} bytes). Aborting before any writes!"
            exit 1
        fi
    done

    (cd "$BOOT_BACKUP_DIR" && sha256sum boot0.bin boot1.bin lk_a.bin lk_b.bin seccfg.bin > sha256sums.txt)
    log_ok "Boot & security backups verified and hashed in $BOOT_BACKUP_DIR/sha256sums.txt"

    if [[ "$DO_FULL_OS_DUMP" -eq 1 ]]; then
        log_info "Dumping all 16 OS/radio/AVB/super partitions to $FULL_BACKUP_DIR ..."
        for part in "${OS_PARTITIONS[@]}"; do
            # Dump _a slot for A/B partitions if needed, or direct partition name
            antumbra_read_part "$part" "$FULL_BACKUP_DIR/${part}.img"
        done
        (cd "$FULL_BACKUP_DIR" && sha256sum *.img > sha256sums.txt)
        log_ok "Full phone OS backup complete."
    fi

    # Compare backed-up boot0 against stock firmware preloader
    BOOT0_SHA=$(sha256sum "$BOOT_BACKUP_DIR/boot0.bin" | awk '{print $1}')
    FW_PL_SHA=$(sha256sum "$FW_PRELOADER" | awk '{print $1}')
    echo ""
    log_info "Phone boot0 SHA256   : $BOOT0_SHA"
    log_info "Firmware PL SHA256   : $FW_PL_SHA"

    if [[ "$BOOT0_SHA" == "$FW_PL_SHA" ]]; then
        log_ok "EXACT MATCH: Phone boot0 matches your stock firmware preloader."
        STEP3_PL_SOURCE="$FW_PRELOADER"
    else
        log_warn "DIFFERENCE DETECTED: Phone boot0 differs from stock firmware preloader (e.g., EMMC_BOOT header padding or different firmware build)."
        echo "Which preloader should Step 3 restore to boot0 and boot1?"
        echo "  [1] Phone's original backed-up boot0.bin (Safest if keeping same generation)"
        echo "  [2] New stock firmware preloader ($(basename "$FW_PRELOADER"))"
        read -rp "Select [1 or 2, default=1]: " PL_CHOICE
        if [[ "${PL_CHOICE:-1}" == "2" ]]; then
            STEP3_PL_SOURCE="$FW_PRELOADER"
        else
            STEP3_PL_SOURCE="$BOOT_BACKUP_DIR/boot0.bin"
        fi
    fi

    echo ""
    read -rp "Backups are safely stored. Type 'YES' to proceed to Step 2 (Unlock & Flash): " CONFIRM_WRITE
    if [[ "$CONFIRM_WRITE" != "YES" ]]; then
        log_info "Aborted by user. No changes were made to the device."
        exit 0
    fi
else
    STEP3_PL_SOURCE="$BOOT_BACKUP_DIR/boot0.bin"
fi

# ------------------------------------------------------------------------------
# 6. STEP 2: TEMPORARY TANUKI EXPLOIT & BOOTLOADER UNLOCK (TANUKI ANTUMBRA)
# ------------------------------------------------------------------------------
echo ""
echo -e "${BOLD}--- STEP 2: Injecting Temporary Kaeru Bootloader & Unlocking (Tanuki Antumbra) ---${NC}"
wait_for_brom "Reconnect Moto G05 in BROM/Preloader mode for Step 2 Exploit"

sudo "$ANTUMBRA_TANUKI" download --da "$DA_FILE" preloader "$TANUKI_PRELOADER"
sudo "$ANTUMBRA_TANUKI" download --da "$DA_FILE" preloader_backup "$TANUKI_PRELOADER"
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash --da "$DA_FILE" lk_a "$TANUKI_KAERU"
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash --da "$DA_FILE" lk_b "$TANUKI_KAERU"
sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

log_info "Waiting for kaeru fastboot device..."
sleep 4
"$FASTBOOT_BIN" wait-for-device

if [[ -f "$TANUKI_BOOT_BL" ]]; then
    "$FASTBOOT_BIN" flash bootloader "$TANUKI_BOOT_BL" || true
fi
"$FASTBOOT_BIN" flashing unlock || "$FASTBOOT_BIN" oem unlock || true
log_warn "If prompted on the phone screen, press Volume Up to confirm bootloader unlock."
sleep 3

# ------------------------------------------------------------------------------
# 7. STEP 3: RESTORE CLEAN PRELOADER & BOTH LK SLOTS (NEW ANTUMBRA v2.0.0)
# ------------------------------------------------------------------------------
echo ""
echo -e "${BOLD}--- STEP 3: Restoring Clean boot0, boot1, lk_a & lk_b (New Antumbra) ---${NC}"
wait_for_brom "Power off and reconnect Moto G05 in BROM/Preloader mode for Step 3 Clean Boot Restore"

if [[ "$RESTORE_ONLY_MODE" -eq 1 ]]; then
    LK_SOURCE="$BOOT_BACKUP_DIR/lk_a.bin"
else
    LK_SOURCE="$SCRIPT_DIR/lk.img"
fi

antumbra_write_part "preloader"        "$STEP3_PL_SOURCE"
antumbra_write_part "preloader_backup" "$STEP3_PL_SOURCE"
antumbra_rsc_flash  "lk_a"             "$LK_SOURCE"
antumbra_rsc_flash  "lk_b"             "$LK_SOURCE"

log_info "Rebooting from Download Agent into clean stock fastboot..."
sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

# ------------------------------------------------------------------------------
# 8. STEP 4: FLASH 16 PARTITIONS VIA LINUX FASTBOOT + RELOCK & REBOOT PROMPTS
# ------------------------------------------------------------------------------
echo ""
echo -e "${BOLD}--- STEP 4: Flashing Stock Partitions via Linux Fastboot ---${NC}"
log_info "Waiting for clean fastboot device..."
"$FASTBOOT_BIN" wait-for-device

FLASH_SOURCE_DIR="$SCRIPT_DIR"
if [[ "$RESTORE_ONLY_MODE" -eq 1 && -s "$FULL_BACKUP_DIR/super.img" ]]; then
    FLASH_SOURCE_DIR="$FULL_BACKUP_DIR"
    log_info "Flashing restored OS partitions from $FULL_BACKUP_DIR ..."
else
    log_info "Flashing all 16 stock firmware partitions from $SCRIPT_DIR ..."
fi

for part in "${OS_PARTITIONS[@]}"; do
    IMG_PATH="$FLASH_SOURCE_DIR/${part}.img"
    if [[ -f "$IMG_PATH" ]]; then
        log_info "fastboot flash ${part} $(basename "$IMG_PATH")"
        "$FASTBOOT_BIN" flash "$part" "$IMG_PATH"
    else
        log_warn "Skipping missing image: $IMG_PATH"
    fi
done

echo ""
read -rp "Do you want to wipe userdata (recommended when switching firmware builds)? [y/N]: " WIPE_CHOICE
if [[ "${WIPE_CHOICE,,}" == "y" || "${WIPE_CHOICE,,}" == "yes" ]]; then
    "$FASTBOOT_BIN" erase userdata || "$FASTBOOT_BIN" -w || true
    "$FASTBOOT_BIN" erase metadata || true
fi

echo ""
log_warn "Bootloader Relock Gate (Optional — Recommended to test booting FIRST while unlocked)"
read -rp "Type 'LOCK' to relock the bootloader now, or press [ENTER] to leave unlocked: " LOCK_CHOICE
if [[ "$LOCK_CHOICE" == "LOCK" ]]; then
    "$FASTBOOT_BIN" flashing lock || "$FASTBOOT_BIN" oem lock || true
    log_warn "Confirm lock on the phone screen if prompted."
else
    log_info "Bootloader left UNLOCKED so you can verify Android boots cleanly."
fi

echo ""
echo -e "${GREEN}${BOLD}======================================================================${NC}"
echo -e "${GREEN}${BOLD}  ALL FLASHING STEPS COMPLETED SUCCESSFULLY!${NC}"
echo -e "${GREEN}${BOLD}======================================================================${NC}"
read -rp "Do you want to reboot the phone now? [Y/n]: " REBOOT_CHOICE
if [[ "${REBOOT_CHOICE,,}" != "n" && "${REBOOT_CHOICE,,}" != "no" ]]; then
    log_info "Rebooting phone via Linux fastboot..."
    "$FASTBOOT_BIN" reboot
else
    log_info "Staying in fastboot mode. Run 'fastboot reboot' whenever you are ready."
fi
