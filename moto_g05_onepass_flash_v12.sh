#!/usr/bin/env bash
# ==============================================================================
# moto_g05_onepass_flash_v12.sh
# Unified Pre-Flight Inspection, Backup & Safe Flash Tool for Moto G05 (XT2523-2)
#
# ==============================================================================
# SYSTEM REQUIREMENTS & DIRECTORY ARCHITECTURE
# ==============================================================================
# 1. Host Linux Tools (must be installed and available in $PATH):
#      - bash, sudo, coreutils (dd, sha256sum, stat, sync, cmp, head, tr), grep, awk
#      - fastboot & adb (e.g., sudo apt install android-sdk-platform-tools)
#      - gcc (optional: only needed if compiling catch_0e8d.c automatically)
#
# 2. Required Dual-Antumbra Directory Layout (CRITICAL — DO NOT MERGE):
#      [A] Flash & Firmware Folder ($SCRIPT_DIR — where this script lives):
#          - moto_g05_onepass_flash_v12.sh
#          - antumbra                  <-- NEW v2.0.0+ binary (Step 1 Read & Step 3 Write)
#          - catch_0e8d (or catch_0e8d.c)
#          - All 18 stock firmware files:
#              preloader.img (or preloader_emmc.img / preloader_raw.img / preloader_lamu.bin),
#              lk.img, boot.img, dtbo.img, vendor_boot.img, init_boot.img,
#              logo.img, modem.img, spmfw.img, scp.img, sspm.img, gz.img,
#              tee.img, vbmeta.img, vbmeta_system.img, vbmeta_vendor.img,
#              elabel.img, super.img
#
#      [B] Tanuki Exploit Folder ($TANUKI_DIR — e.g., ./tanuki or ../tanuki):
#          - tanuki/bin/antumbra       <-- ORIGINAL tanuki binary (Step 2 ONLY)
#          - tanuki/bin/DA_BR.bin
#          - tanuki/bin/preloader_raw.img
#          - tanuki/bin/lamu-kaeru.bin
#          - tanuki/bin/boot-bootloader.bin
#
# ==============================================================================
# STATE-DRIVEN WORKFLOW (3 EXPLICIT CASES)
# ==============================================================================
#   PRE-FLIGHT : Checks live fastboot (if connected) for anti-rollback / patch
#                date downgrade BEFORE BROM changes anything, then inspects
#                current boot0/boot1 on the device via NEW $SCRIPT_DIR/antumbra.
#
#   CASE A — TANUKI PRELOADER DETECTED ON DEVICE (preloader_raw.img / kaeru):
#     Never overwrites your saved backup with dirty tanuki files!
#     [1] Restore original backed-up preloader (boot0, boot1, lk_a, lk_b) ONLY
#         and exit without touching the 16 OS partitions.
#     [2] Flash ALL new firmware (stock preloader + lk.img + all 16 .img files).
#
#   CASE B — NON-TANUKI PRELOADER DIFFERENT FROM FIRMWARE PRELOADER:
#     Automatically backs up original boot0, boot1, lk_a, lk_b, seccfg (never
#     overwriting an older clean backup without archiving), then alerts you and
#     asks confirmation before flashing the new firmware images.
#
#   CASE C — FIRMWARE TO FLASH IS OLDER THAN PHONE'S PRESENT BUILD / PATCH:
#     Detects older security patch / rollback index BEFORE tanuki touches
#     preloader, and gives you:
#     [1] Back up current boot0/boot1/lk/seccfg and CONTINUE flashing (with
#         automatic relock protection enabled).
#     [2] CANCEL immediately without running tanuki or altering preloader.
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

for bin_path in "$ANTUMBRA_NEW" "$ANTUMBRA_TANUKI"; do
    if [[ ! -x "$bin_path" ]]; then
        if [[ -f "$bin_path" ]]; then
            chmod +x "$bin_path"
        else
            log_err "Required antumbra binary not found: $bin_path"
            exit 1
        fi
    fi
done

for req_tanuki in "$DA_FILE" "$TANUKI_PRELOADER" "$TANUKI_KAERU"; do
    if [[ ! -f "$req_tanuki" ]]; then
        log_err "Missing required tanuki payload: $req_tanuki"
        exit 1
    fi
done

if command -v fastboot >/dev/null 2>&1; then
    FASTBOOT_BIN="$(command -v fastboot)"
elif [[ -x "$TANUKI_DIR/bin/fastboot" ]]; then
    FASTBOOT_BIN="$TANUKI_DIR/bin/fastboot"
    log_warn "System fastboot not in \$PATH; falling back to $FASTBOOT_BIN"
else
    log_err "fastboot not found in Linux \$PATH or $TANUKI_DIR/bin/fastboot."
    exit 1
fi

# ------------------------------------------------------------------------------
# 2. VERIFY FIRMWARE DIRECTORY & EXTRACT PACKAGE METADATA
# ------------------------------------------------------------------------------
echo -e "${BOLD}======================================================================${NC}"
echo -e "${BOLD}  Moto G05 (lamu / XT2523-2) State-Aware Backup & Flash Tool (v12)${NC}"
echo -e "${BOLD}======================================================================${NC}"
log_info "Flash Dir      : $SCRIPT_DIR"
log_info "New Antumbra   : $ANTUMBRA_NEW"
log_info "Tanuki Antumbra: $ANTUMBRA_TANUKI"
log_info "Fastboot       : $FASTBOOT_BIN"

# Prefer EMMC_BOOT preloader.img / preloader_emmc.img over raw preloader
FW_PRELOADER=""
for pl_name in "preloader.img" "preloader_emmc.img" "preloader_raw.img" "preloader_lamu.bin"; do
    if [[ -f "$SCRIPT_DIR/$pl_name" ]]; then
        FW_PRELOADER="$SCRIPT_DIR/$pl_name"
        break
    fi
done

if [[ -z "$FW_PRELOADER" ]]; then
    log_err "No stock firmware preloader found in $SCRIPT_DIR."
    exit 1
fi
log_ok "Firmware Preloader: $(basename "$FW_PRELOADER")"

REQUIRED_IMGS=(
    "lk.img" "boot.img" "dtbo.img" "vendor_boot.img" "init_boot.img"
    "logo.img" "modem.img" "spmfw.img" "scp.img" "sspm.img" "gz.img"
    "tee.img" "vbmeta.img" "vbmeta_system.img" "vbmeta_vendor.img"
    "elabel.img" "super.img"
)

OS_PARTITIONS=(
    "boot" "dtbo" "vendor_boot" "init_boot" "logo" "modem" "spmfw" "scp"
    "sspm" "gz" "tee" "vbmeta" "vbmeta_system" "vbmeta_vendor" "elabel" "super"
)

MISSING_IMGS=0
for img in "${REQUIRED_IMGS[@]}"; do
    if [[ ! -f "$SCRIPT_DIR/$img" ]]; then
        log_err "Missing firmware image: $SCRIPT_DIR/$img"
        MISSING_IMGS=1
    fi
done
if [[ "$MISSING_IMGS" -ne 0 ]]; then
    exit 1
fi
log_ok "All 17 stock partition images + preloader verified."

# Extract firmware patch date (YYYY-MM-DD -> YYYYMMDD) if present in vbmeta/boot
FW_PATCH_DATE=""
if [[ -f "$SCRIPT_DIR/vbmeta.img" ]]; then
    FW_PATCH_DATE=$(strings "$SCRIPT_DIR/vbmeta.img" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | head -n1 || true)
fi
if [[ -z "$FW_PATCH_DATE" && -f "$SCRIPT_DIR/boot.img" ]]; then
    FW_PATCH_DATE=$(strings "$SCRIPT_DIR/boot.img" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | head -n1 || true)
fi
FW_PATCH_NUM="${FW_PATCH_DATE//-/}"
if [[ -n "$FW_PATCH_DATE" ]]; then
    log_info "Firmware Package Patch Date: $FW_PATCH_DATE ($FW_PATCH_NUM)"
fi

# Optional USB handshake helper
CATCH_BIN=""
if [[ -x "$SCRIPT_DIR/catch_0e8d" ]]; then
    CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
elif [[ -f "$SCRIPT_DIR/catch_0e8d.c" ]] && command -v gcc >/dev/null 2>&1; then
    gcc -O2 "$SCRIPT_DIR/catch_0e8d.c" -o "$SCRIPT_DIR/catch_0e8d" && CATCH_BIN="$SCRIPT_DIR/catch_0e8d"
fi

wait_for_brom() {
    local prompt_msg="$1"
    echo ""
    echo -e "${YELLOW}${BOLD}>>> ACTION REQUIRED: ${prompt_msg}${NC}"
    echo "    1. Power off the Moto G05 completely (hold Power 15s until black)."
    echo "    2. Hold Vol+ and Vol- together, then connect USB-C cable."
    if [[ -n "$CATCH_BIN" ]]; then
        log_info "Running catch_0e8d to catch MediaTek 0x0e8d handshake..."
        sudo "$CATCH_BIN" || true
    else
        read -rp "    Press [ENTER] immediately as you plug in the phone..."
    fi
}

antumbra_read_part() {
    local part="$1"
    local out_file="$2"
    log_info "Reading partition '${part}' -> $(basename "$out_file") ..."
    sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "$part" "$out_file"
}

antumbra_write_part() {
    local part="$1"
    local in_file="$2"
    log_info "Writing $(basename "$in_file") -> partition '${part}' ..."
    sudo "$ANTUMBRA_NEW" download --da "$DA_FILE" "$part" "$in_file"
}

antumbra_rsc_flash() {
    local part="$1"
    local in_file="$2"
    log_info "Flashing signed resource $(basename "$in_file") -> '${part}' ..."
    if ! sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"; then
        log_warn "v2.0.0 x-flash rsc-flash failed; using tanuki antumbra fallback..."
        sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"
    fi
}

# Helper: Compare first N bytes of dump against a reference image (ignores trailing partition zero-padding)
prefix_matches_file() {
    local dump_file="$1"
    local ref_file="$2"
    [[ -f "$dump_file" && -f "$ref_file" ]] || return 1
    local ref_size
    ref_size=$(stat -c%s "$ref_file" 2>/dev/null || echo 0)
    [[ "$ref_size" -gt 0 ]] || return 1
    local dump_size
    dump_size=$(stat -c%s "$dump_file" 2>/dev/null || echo 0)
    [[ "$dump_size" -ge "$ref_size" ]] || return 1
    cmp -n "$ref_size" -s "$dump_file" "$ref_file"
}

# Helper: Check if a preloader dump matches tanuki's preloader_raw.img (directly or after 2048-byte EMMC_BOOT header)
is_tanuki_preloader() {
    local dump_file="$1"
    local ref_size
    ref_size=$(stat -c%s "$TANUKI_PRELOADER" 2>/dev/null || echo 0)
    [[ "$ref_size" -gt 0 ]] || return 1
    if cmp -n "$ref_size" -s "$dump_file" "$TANUKI_PRELOADER"; then
        return 0
    fi
    if dd if="$dump_file" bs=1 skip=2048 count="$ref_size" 2>/dev/null | cmp -s - "$TANUKI_PRELOADER"; then
        return 0
    fi
    return 1
}

# ------------------------------------------------------------------------------
# 3. CASE C EARLY CHECK: LIVE FASTBOOT ANTI-ROLLBACK / OLDER FIRMWARE DETECTION
# ------------------------------------------------------------------------------
IS_OLDER_FIRMWARE=0
PHONE_PATCH_NUM=""
if "$FASTBOOT_BIN" devices 2>/dev/null | grep -q 'fastboot'; then
    log_info "Live fastboot device detected — checking anti-rollback / patch version..."
    FB_VARS=$("$FASTBOOT_BIN" getvar all 2>&1 || true)
    PHONE_PATCH_NUM=$(echo "$FB_VARS" | grep -iE 'rollback|security-patch|patch' | grep -oE '20[2-3][0-9]-?[0-1][0-9]-?[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
    if [[ -n "$PHONE_PATCH_NUM" && -n "$FW_PATCH_NUM" ]]; then
        log_info "Phone Rollback/Patch : $PHONE_PATCH_NUM | Firmware Package: $FW_PATCH_NUM"
        if [[ "$FW_PATCH_NUM" -lt "$PHONE_PATCH_NUM" ]]; then
            IS_OLDER_FIRMWARE=1
        fi
    fi
fi

if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
    echo ""
    echo -e "${RED}${BOLD}======================================================================${NC}"
    echo -e "${RED}${BOLD}  CASE C ALERT: FIRMWARE TO FLASH ($FW_PATCH_NUM) IS OLDER THAN PHONE ($PHONE_PATCH_NUM)${NC}"
    echo -e "${RED}${BOLD}======================================================================${NC}"
    echo "Flashing older firmware over a newer security patch triggers anti-rollback"
    echo "checks if the bootloader is ever relocked, and preloader versions differ."
    echo ""
    echo "Choose how to proceed BEFORE tanuki modifies preloader:"
    echo "  [1] Back up current boot0/boot1/lk/seccfg and CONTINUE flashing (keeps bootloader UNLOCKED)"
    echo "  [2] CANCEL now without running tanuki or changing preloader (Recommended if no backup exists)"
    read -rp "Select [1 or 2, default=2]: " CASE_C_CHOICE
    if [[ "${CASE_C_CHOICE:-2}" != "1" ]]; then
        log_info "Cancelled safely before tanuki altered preloader. No changes made."
        exit 0
    fi
    log_warn "Proceeding with backup + flash. Bootloader relock will be DISABLED for safety."
fi

# ------------------------------------------------------------------------------
# 4. INSPECT LIVE DEVICE BOOT0/BOOT1/LK IN BROM MODE (NON-DESTRUCTIVE READ)
# ------------------------------------------------------------------------------
BOOT_BACKUP_DIR="$SCRIPT_DIR/backup_original_preloader"
PROBE_DIR="$SCRIPT_DIR/.probe_current_boot"
mkdir -p "$BOOT_BACKUP_DIR" "$PROBE_DIR"

echo ""
echo -e "${BOLD}--- PRE-FLIGHT BROM INSPECTION: Checking Current Preloader on Phone ---${NC}"
wait_for_brom "Connect Moto G05 in BROM/Preloader mode to inspect current boot0/boot1"

antumbra_read_part "preloader"        "$PROBE_DIR/cur_boot0.bin"
antumbra_read_part "preloader_backup" "$PROBE_DIR/cur_boot1.bin"
antumbra_read_part "lk_a"             "$PROBE_DIR/cur_lk_a.bin"
antumbra_read_part "lk_b"             "$PROBE_DIR/cur_lk_b.bin"
antumbra_read_part "seccfg"           "$PROBE_DIR/cur_seccfg.bin"

for pfile in cur_boot0.bin cur_boot1.bin cur_lk_a.bin cur_lk_b.bin; do
    FSIZE=$(stat -c%s "$PROBE_DIR/$pfile" 2>/dev/null || echo 0)
    if [[ "$FSIZE" -lt 65536 ]]; then
        log_err "Failed to read valid $pfile (${FSIZE} bytes). Aborting safely."
        exit 1
    fi
done

# Classify current device preloader state
DEVICE_HAS_TANUKI=0
if is_tanuki_preloader "$PROBE_DIR/cur_boot0.bin" || is_tanuki_preloader "$PROBE_DIR/cur_boot1.bin" || \
   prefix_matches_file "$PROBE_DIR/cur_lk_a.bin" "$TANUKI_KAERU" || prefix_matches_file "$PROBE_DIR/cur_lk_b.bin" "$TANUKI_KAERU"; then
    DEVICE_HAS_TANUKI=1
fi

DEVICE_MATCHES_FW_PL=0
if prefix_matches_file "$PROBE_DIR/cur_boot0.bin" "$FW_PRELOADER"; then
    DEVICE_MATCHES_FW_PL=1
fi

# Check if an existing clean backup is already stored on disk
HAS_CLEAN_BACKUP=0
if [[ -s "$BOOT_BACKUP_DIR/boot0.bin" && -s "$BOOT_BACKUP_DIR/boot1.bin" && \
      -s "$BOOT_BACKUP_DIR/lk_a.bin" && -s "$BOOT_BACKUP_DIR/lk_b.bin" ]]; then
    if ! is_tanuki_preloader "$BOOT_BACKUP_DIR/boot0.bin" && ! is_tanuki_preloader "$BOOT_BACKUP_DIR/boot1.bin"; then
        HAS_CLEAN_BACKUP=1
    fi
fi

# Check if probed non-tanuki preloader appears newer than firmware
PROBE_PATCH_NUM=$(strings "$PROBE_DIR/cur_lk_a.bin" "$PROBE_DIR/cur_boot0.bin" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
if [[ -n "$PROBE_PATCH_NUM" && -n "$FW_PATCH_NUM" && "$FW_PATCH_NUM" -lt "$PROBE_PATCH_NUM" && "$IS_OLDER_FIRMWARE" -eq 0 ]]; then
    IS_OLDER_FIRMWARE=1
    echo ""
    echo -e "${RED}${BOLD}======================================================================${NC}"
    echo -e "${RED}${BOLD}  CASE C ALERT: FIRMWARE ($FW_PATCH_NUM) IS OLDER THAN PHONE ($PROBE_PATCH_NUM)${NC}"
    echo -e "${RED}${BOLD}======================================================================${NC}"
    echo "Choose how to proceed BEFORE tanuki modifies preloader:"
    echo "  [1] Back up current boot0/boot1/lk/seccfg and CONTINUE flashing (keeps bootloader UNLOCKED)"
    echo "  [2] CANCEL now without running tanuki or changing preloader"
    read -rp "Select [1 or 2, default=2]: " CASE_C_BROM_CHOICE
    if [[ "${CASE_C_BROM_CHOICE:-2}" != "1" ]]; then
        rm -rf "$PROBE_DIR"
        log_info "Cancelled safely before tanuki altered preloader. No changes made."
        exit 0
    fi
fi

# ------------------------------------------------------------------------------
# 5. EXECUTE MATCHING CASE (CASE A vs CASE B)
# ------------------------------------------------------------------------------
ACTION_MODE="" # "RESTORE_BACKUP_ONLY" or "FLASH_ALL_NEW"
STEP3_PL_SOURCE=""
STEP3_LK_SOURCE=""

if [[ "$DEVICE_HAS_TANUKI" -eq 1 ]]; then
    # ==========================================================================
    # CASE A: TANUKI PRELOADER DETECTED ON DEVICE
    # ==========================================================================
    echo ""
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    echo -e "${YELLOW}${BOLD}  CASE A: TANUKI PRELOADER DETECTED ON DEVICE${NC}"
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    log_warn "Your phone currently has tanuki's temporary preloader/kaeru on boot0/boot1."
    log_ok   "Existing clean backup in $BOOT_BACKUP_DIR will NOT be overwritten."
    echo ""
    echo "Select an option:"
    if [[ "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        echo "  [1] Restore backed-up preloader & lk ONLY (boot0, boot1, lk_a, lk_b) — do NOT change the 16 OS files"
    else
        echo "  [1] (Unavailable — no clean backup found in $BOOT_BACKUP_DIR)"
    fi
    echo "  [2] Flash ALL new firmware (new stock preloader + lk.img + all 16 .img files)"
    read -rp "Select [1 or 2]: " CASE_A_CHOICE

    if [[ "$CASE_A_CHOICE" == "1" ]]; then
        if [[ "$HAS_CLEAN_BACKUP" -ne 1 ]]; then
            log_err "Cannot restore backup: no verified clean backup exists in $BOOT_BACKUP_DIR."
            exit 1
        fi
        ACTION_MODE="RESTORE_BACKUP_ONLY"
        log_ok "Selected [1]: Restoring backed-up boot0, boot1, lk_a, lk_b ONLY."
    elif [[ "$CASE_A_CHOICE" == "2" ]]; then
        ACTION_MODE="FLASH_ALL_NEW"
        STEP3_PL_SOURCE="$FW_PRELOADER"
        STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
        log_ok "Selected [2]: Flashing ALL new firmware (stock preloader + lk.img + 16 OS images)."
    else
        log_err "Invalid choice. Aborting without changes."
        exit 1
    fi

else
    # ==========================================================================
    # CASE B: NON-TANUKI PRELOADER ON DEVICE
    # ==========================================================================
    echo ""
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${CYAN}${BOLD}  CASE B: CLEAN (NON-TANUKI) PRELOADER DETECTED ON DEVICE${NC}"
    echo -e "${CYAN}${BOLD}======================================================================${NC}"

    # Archive previous clean backup if one already exists and differs from current phone
    if [[ "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        if ! cmp -s "$PROBE_DIR/cur_boot0.bin" "$BOOT_BACKUP_DIR/boot0.bin"; then
            ARCHIVE_DIR="${BOOT_BACKUP_DIR}_$(date +%Y%m%d_%H%M%S)"
            mv "$BOOT_BACKUP_DIR" "$ARCHIVE_DIR"
            mkdir -p "$BOOT_BACKUP_DIR"
            log_info "Archived previous backup to $ARCHIVE_DIR"
        fi
    fi

    # Save verified original backup
    cp "$PROBE_DIR/cur_boot0.bin"  "$BOOT_BACKUP_DIR/boot0.bin"
    cp "$PROBE_DIR/cur_boot1.bin"  "$BOOT_BACKUP_DIR/boot1.bin"
    cp "$PROBE_DIR/cur_lk_a.bin"   "$BOOT_BACKUP_DIR/lk_a.bin"
    cp "$PROBE_DIR/cur_lk_b.bin"   "$BOOT_BACKUP_DIR/lk_b.bin"
    cp "$PROBE_DIR/cur_seccfg.bin" "$BOOT_BACKUP_DIR/seccfg.bin"
    (cd "$BOOT_BACKUP_DIR" && sha256sum boot0.bin boot1.bin lk_a.bin lk_b.bin seccfg.bin > sha256sums.txt)
    log_ok "Original boot0, boot1, lk_a, lk_b, and seccfg backed up to $BOOT_BACKUP_DIR"

    if [[ "$DEVICE_MATCHES_FW_PL" -eq 1 ]]; then
        log_ok "Phone preloader matches firmware preloader ($(basename "$FW_PRELOADER"))."
    else
        log_warn "ALERT: Phone's current preloader differs from firmware preloader ($(basename "$FW_PRELOADER"))!"
        log_warn "Your original preloader has been safely backed up above."
    fi

    echo ""
    read -rp "Backup complete. Type 'YES' (or 'yes') to continue flashing the new firmware images, or anything else to cancel: " CONFIRM_CASE_B
    if [[ "${CONFIRM_CASE_B,,}" != "yes" && "${CONFIRM_CASE_B,,}" != "y" ]]; then
        rm -rf "$PROBE_DIR"
        log_info "Aborted by user after backup. No changes were made to the device."
        exit 0
    fi

    ACTION_MODE="FLASH_ALL_NEW"
    STEP3_PL_SOURCE="$FW_PRELOADER"
    STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
fi

rm -rf "$PROBE_DIR"

# ------------------------------------------------------------------------------
# 6. EXECUTE RESTORE-ONLY (CASE A OPTION 1) OR FULL FLASH (STEP 2 -> 3 -> 4)
# ------------------------------------------------------------------------------
if [[ "$ACTION_MODE" == "RESTORE_BACKUP_ONLY" ]]; then
    echo ""
    echo -e "${BOLD}--- RESTORING ORIGINAL BACKED-UP BOOT0, BOOT1, LK_A & LK_B ONLY ---${NC}"
    wait_for_brom "Reconnect Moto G05 in BROM/Preloader mode to restore backed-up preloader & lk"

    antumbra_write_part "preloader"        "$BOOT_BACKUP_DIR/boot0.bin"
    antumbra_write_part "preloader_backup" "$BOOT_BACKUP_DIR/boot1.bin"
    antumbra_rsc_flash  "lk_a"             "$BOOT_BACKUP_DIR/lk_a.bin"
    antumbra_rsc_flash  "lk_b"             "$BOOT_BACKUP_DIR/lk_b.bin"

    log_info "Rebooting device..."
    sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  ORIGINAL PRELOADER & LK RESTORED! (16 OS PARTITIONS UNTOUCHED)${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    exit 0
fi

# --- STEP 2: TEMPORARY TANUKI EXPLOIT & UNLOCK ---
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
log_warn "If prompted on the phone screen, press Volume Up to confirm unlock."
sleep 3

# --- STEP 3: RESTORE CLEAN PRELOADER & BOTH LK SLOTS ---
echo ""
echo -e "${BOLD}--- STEP 3: Writing Clean Stock Preloader & lk.img (New Antumbra) ---${NC}"
wait_for_brom "Power off and reconnect Moto G05 in BROM/Preloader mode for Step 3 Clean Boot Write"

antumbra_write_part "preloader"        "$STEP3_PL_SOURCE"
antumbra_write_part "preloader_backup" "$STEP3_PL_SOURCE"
antumbra_rsc_flash  "lk_a"             "$STEP3_LK_SOURCE"
antumbra_rsc_flash  "lk_b"             "$STEP3_LK_SOURCE"

log_info "Rebooting from Download Agent into clean stock fastboot..."
sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

# --- STEP 4: FLASH ALL 16 NEW OS PARTITIONS VIA LINUX FASTBOOT ---
echo ""
echo -e "${BOLD}--- STEP 4: Flashing All 16 Stock Partitions via Linux Fastboot ---${NC}"
log_info "Waiting for clean fastboot device..."
"$FASTBOOT_BIN" wait-for-device

for part in "${OS_PARTITIONS[@]}"; do
    IMG_PATH="$SCRIPT_DIR/${part}.img"
    log_info "fastboot flash ${part} $(basename "$IMG_PATH")"
    "$FASTBOOT_BIN" flash "$part" "$IMG_PATH"
done

echo ""
read -rp "Do you want to wipe userdata (recommended when switching firmware builds)? [y/N]: " WIPE_CHOICE
if [[ "${WIPE_CHOICE,,}" == "y" || "${WIPE_CHOICE,,}" == "yes" ]]; then
    "$FASTBOOT_BIN" erase userdata || "$FASTBOOT_BIN" -w || true
    "$FASTBOOT_BIN" erase metadata || true
fi

echo ""
if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
    log_warn "ANTI-ROLLBACK GUARD: Firmware is older than phone's original patch level."
    log_warn "Bootloader relock is SKIPPED automatically so the device boots safely."
else
    log_warn "Bootloader Relock Gate (Optional — Recommended to test booting FIRST while unlocked)"
    read -rp "Type 'LOCK' to relock the bootloader now, or press [ENTER] to leave unlocked: " LOCK_CHOICE
    if [[ "$LOCK_CHOICE" == "LOCK" ]]; then
        "$FASTBOOT_BIN" flashing lock || "$FASTBOOT_BIN" oem lock || true
        log_warn "Confirm lock on the phone screen if prompted."
    else
        log_info "Bootloader left UNLOCKED so you can verify Android boots cleanly."
    fi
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
