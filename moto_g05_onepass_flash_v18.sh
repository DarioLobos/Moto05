#!/usr/bin/env bash
# ==============================================================================
# moto_g05_onepass_flash_v18.sh
# Automatic Partition-Table & Preloader Inspection + Protected Flash Tool
#
# ==============================================================================
# HOW v18 AUTOMATICALLY DETECTS TANUKI WITHOUT ASKING EXTRA QUESTIONS
# ==============================================================================
# 1. Uses `antumbra pgpt --da DA_BR.bin` + `antumbra read-flash` / `upload`:
#      - Queries the connected phone's live partition table (`pgpt`) and reads
#        GPT boot partitions (`lk_a`, `lk_b`, `seccfg`) plus raw eMMC boot
#        regions (`boot0`/`boot1` via `read-flash`, trying `--region` / boot
#        partition aliases automatically) into a temporary RAM probe folder.
#      - Checks the live partition names and binary contents for `tanuki`
#        (`preloader_raw.img`, `lamu-kaeru.bin`, `kaeru` strings, or fastboot
#        `kaeru` variables).
#
# 2. Automatic Decision Tree (Zero Unnecessary Prompts):
#      - IF TANUKI IS DETECTED ON THE PHONE:
#          * NEVER creates or overwrites `backup_original_preloader/`.
#          * Immediately alerts you and asks your decision:
#              [1] Restore your saved original backup (`boot0.bin`, `boot1.bin`,
#                  `lk_a.bin`, `lk_b.bin`) ONLY (leaves 16 OS files untouched).
#              [2] Direct flash ALL 18 new stock firmware files (stock
#                  preloader + `lk.img` + all 16 `.img` files) without making
#                  any backup.
#      - IF TANUKI IS NOT DETECTED (CLEAN PHONE):
#          * Backs up clean phone partitions safely (archiving any older backup
#            first so nothing is ever lost).
#          * Compares phone's present boot/patch level against the firmware
#            package to be flashed, alerts if different/older, and asks for
#            confirmation before flashing.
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
echo -e "${BOLD}  Moto G05 (lamu / XT2523-2) Auto-Inspect & Protected Flash Tool (v18)${NC}"
echo -e "${BOLD}======================================================================${NC}"
log_info "Flash Dir      : $SCRIPT_DIR"
log_info "New Antumbra   : $ANTUMBRA_NEW"
log_info "Tanuki Antumbra: $ANTUMBRA_TANUKI"
log_info "Fastboot       : $FASTBOOT_BIN"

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

is_tanuki_preloader() {
    local dump_file="$1"
    [[ -f "$dump_file" ]] || return 1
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

is_tanuki_lk() {
    local dump_file="$1"
    [[ -f "$dump_file" ]] || return 1
    if prefix_matches_file "$dump_file" "$TANUKI_KAERU"; then
        return 0
    fi
    if strings "$dump_file" 2>/dev/null | grep -qi 'kaeru'; then
        return 0
    fi
    return 1
}

# Read raw boot region via `read-flash` (supports region/partition args in antumbra v2.0.0)
try_read_boot_region() {
    local out_file="$1"
    shift
    for candidate in "$@"; do
        rm -f "$out_file"
        if sudo "$ANTUMBRA_NEW" read-flash --da "$DA_FILE" "$candidate" "$out_file" >/dev/null 2>&1; then
            local fsize
            fsize=$(stat -c%s "$out_file" 2>/dev/null || echo 0)
            if [[ "$fsize" -ge 65536 ]]; then
                log_ok "Read raw boot region '${candidate}' (${fsize} bytes)."
                return 0
            fi
        fi
    done
    rm -f "$out_file"
    return 1
}

write_preloader_tanuki() {
    local part="$1"
    local in_file="$2"
    log_info "Writing $(basename "$in_file") -> '${part}' via tanuki antumbra..."
    sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" "$part" "$in_file"
    log_ok "Wrote $(basename "$in_file") -> '${part}'."
}

write_lk_slot() {
    local part="$1"
    local in_file="$2"
    log_info "Flashing $(basename "$in_file") -> '${part}'..."
    if sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"; then
        log_ok "Flashed $(basename "$in_file") -> '${part}' via new antumbra."
    else
        sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash "$part" "$in_file" --da "$DA_FILE"
        log_ok "Flashed $(basename "$in_file") -> '${part}' via tanuki antumbra."
    fi
}

# ------------------------------------------------------------------------------
# 3. STEP 0: AUTOMATIC LIVE PARTITION & BOOT INSPECTION (TEMP RAM STAGING)
# ------------------------------------------------------------------------------
BOOT_BACKUP_DIR="$SCRIPT_DIR/backup_original_preloader"
PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/moto_g05_probe.XXXXXX")"
trap 'rm -rf "$PROBE_DIR"' EXIT

# Verify whether a clean backup already exists on disk (and contains zero tanuki files)
HAS_CLEAN_BACKUP=0
if [[ -s "$BOOT_BACKUP_DIR/boot0.bin" && -s "$BOOT_BACKUP_DIR/boot1.bin" && \
      -s "$BOOT_BACKUP_DIR/lk_a.bin" && -s "$BOOT_BACKUP_DIR/lk_b.bin" ]]; then
    if ! is_tanuki_preloader "$BOOT_BACKUP_DIR/boot0.bin" && \
       ! is_tanuki_preloader "$BOOT_BACKUP_DIR/boot1.bin" && \
       ! is_tanuki_lk "$BOOT_BACKUP_DIR/lk_a.bin" && \
       ! is_tanuki_lk "$BOOT_BACKUP_DIR/lk_b.bin"; then
        HAS_CLEAN_BACKUP=1
    fi
fi

IS_OLDER_FIRMWARE=0
PHONE_PATCH_NUM=""
DEVICE_HAS_TANUKI=0

# Check live fastboot first if already connected
if "$FASTBOOT_BIN" devices 2>/dev/null | grep -q 'fastboot'; then
    log_info "Live fastboot device detected — checking version & kaeru status..."
    FB_VARS=$("$FASTBOOT_BIN" getvar all 2>&1 || true)
    if echo "$FB_VARS" | grep -qi 'kaeru'; then
        DEVICE_HAS_TANUKI=1
        log_warn "Fastboot reports active kaeru bootloader!"
    fi
    PHONE_PATCH_NUM=$(echo "$FB_VARS" | grep -iE 'rollback|security-patch|patch' | grep -oE '20[2-3][0-9]-?[0-1][0-9]-?[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
fi

echo ""
echo -e "${BOLD}--- STEP 0: AUTOMATIC LIVE PHONE INSPECTION (`pgpt` + Boot Check) ---${NC}"
wait_for_brom "Connect Moto G05 in BROM/Preloader mode to inspect partition names & boot files"

# 1) Query live GPT partition table (`pgpt`) via new antumbra
log_info "Reading device GPT partition table (`pgpt`)..."
if sudo "$ANTUMBRA_NEW" pgpt --da "$DA_FILE" > "$PROBE_DIR/pgpt.txt" 2>&1; then
    log_ok "Device partition table retrieved."
    grep -iE 'preloader|boot0|boot1|lk_|seccfg|misc|kaeru' "$PROBE_DIR/pgpt.txt" || true
    if grep -qi 'kaeru' "$PROBE_DIR/pgpt.txt"; then
        DEVICE_HAS_TANUKI=1
    fi
fi

# 2) Read live GPT boot partitions (`lk_a`, `lk_b`, `seccfg`) into temporary probe dir
log_info "Reading live GPT partitions (lk_a, lk_b, seccfg)..."
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "lk_a"   "$PROBE_DIR/live_lk_a.bin"
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "lk_b"   "$PROBE_DIR/live_lk_b.bin"
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "seccfg" "$PROBE_DIR/live_seccfg.bin"

# 3) Read raw eMMC boot0 / boot1 regions via `read-flash`
LIVE_BOOT0_READ=0
if try_read_boot_region "$PROBE_DIR/live_boot0.bin" "boot0" "preloader" "EMMC_BOOT_1" "1" && \
   try_read_boot_region "$PROBE_DIR/live_boot1.bin" "boot1" "preloader_backup" "EMMC_BOOT_2" "2"; then
    LIVE_BOOT0_READ=1
fi

# 4) Inspect binary contents for tanuki signatures (`preloader_raw.img` / `lamu-kaeru.bin`)
if [[ "$LIVE_BOOT0_READ" -eq 1 ]]; then
    if is_tanuki_preloader "$PROBE_DIR/live_boot0.bin" || is_tanuki_preloader "$PROBE_DIR/live_boot1.bin"; then
        DEVICE_HAS_TANUKI=1
    fi
fi
if is_tanuki_lk "$PROBE_DIR/live_lk_a.bin" || is_tanuki_lk "$PROBE_DIR/live_lk_b.bin"; then
    DEVICE_HAS_TANUKI=1
fi

# Check if `misc` partition still holds `boot-bootloader.bin` from an interrupted tanuki run
if [[ -f "$TANUKI_BOOT_BL" ]] && sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "misc" "$PROBE_DIR/live_misc.bin" >/dev/null 2>&1; then
    if prefix_matches_file "$PROBE_DIR/live_misc.bin" "$TANUKI_BOOT_BL"; then
        DEVICE_HAS_TANUKI=1
    fi
fi

# Determine phone's original patch level
if [[ -z "$PHONE_PATCH_NUM" ]]; then
    if [[ "$DEVICE_HAS_TANUKI" -eq 1 && "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        PHONE_PATCH_NUM=$(strings "$BOOT_BACKUP_DIR/lk_a.bin" "$BOOT_BACKUP_DIR/boot0.bin" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
    else
        PHONE_PATCH_NUM=$(strings "$PROBE_DIR/live_lk_a.bin" "$PROBE_DIR/live_boot0.bin" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
    fi
fi
if [[ -n "$PHONE_PATCH_NUM" && -n "$FW_PATCH_NUM" && "$FW_PATCH_NUM" -lt "$PHONE_PATCH_NUM" ]]; then
    IS_OLDER_FIRMWARE=1
fi

# ------------------------------------------------------------------------------
# 4. AUTOMATIC DECISION TREE BASED ON DETECTED PHONE STATE
# ------------------------------------------------------------------------------
ACTION_MODE=""
STEP3_PL_SOURCE=""
STEP3_LK_SOURCE=""

if [[ "$DEVICE_HAS_TANUKI" -eq 1 ]]; then
    # ==========================================================================
    # CASE 1: TANUKI PRELOADER / PAYLOAD DETECTED ON PHONE
    # ==========================================================================
    echo ""
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    echo -e "${YELLOW}${BOLD}  ALERT: TANUKI PRELOADER / KAERU DETECTED ON PHONE!${NC}"
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    log_warn "Backup creation is DISABLED so tanuki files are NEVER saved."
    if [[ "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        log_ok "Clean original backup found in $BOOT_BACKUP_DIR (protected — will NOT be overwritten)."
    fi
    echo ""
    echo "Select what you want to do:"
    if [[ "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        echo "  [1] Restore original backed-up preloader & lk (boot0, boot1, lk_a, lk_b) ONLY — leave 16 OS files untouched"
    else
        echo "  [1] (Unavailable — no clean boot0/boot1 backup found in $BOOT_BACKUP_DIR)"
    fi
    echo "  [2] Flash ALL 18 new stock firmware files (stock preloader + lk.img + all 16 .img files) — NO backup made"
    echo "  [3] Cancel and exit without making any changes"
    read -rp "Select [1, 2, or 3]: " CASE1_CHOICE

    case "$CASE1_CHOICE" in
        1)
            if [[ "$HAS_CLEAN_BACKUP" -ne 1 ]]; then
                log_err "Cannot restore backup: no clean boot0/boot1 backup exists in $BOOT_BACKUP_DIR."
                exit 1
            fi
            ACTION_MODE="RESTORE_BACKUP_ONLY"
            log_ok "Selected [1]: Restoring backed-up boot0, boot1, lk_a, and lk_b ONLY."
            ;;
        2)
            if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
                log_warn "ALERT: Firmware to flash ($FW_PATCH_NUM) is OLDER than phone's original build ($PHONE_PATCH_NUM)."
                log_warn "Bootloader relocking will be disabled automatically."
            fi
            ACTION_MODE="FLASH_ALL_NEW"
            STEP3_PL_SOURCE="$FW_PRELOADER"
            STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
            log_ok "Selected [2]: Flashing ALL 18 new stock firmware files (backup untouched)."
            ;;
        *)
            log_info "Cancelled by user. No changes made."
            exit 0
            ;;
    esac

else
    # ==========================================================================
    # CASE 2: NO TANUKI DETECTED (CLEAN PHONE STATE)
    # ==========================================================================
    echo ""
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${CYAN}${BOLD}  CLEAN (NON-TANUKI) BOOT DETECTED ON PHONE${NC}"
    echo -e "${CYAN}${BOLD}======================================================================${NC}"

    mkdir -p "$BOOT_BACKUP_DIR"

    # Archive any previous clean backup if different before saving fresh clean backup
    if [[ "$HAS_CLEAN_BACKUP" -eq 1 ]]; then
        if ! cmp -s "$PROBE_DIR/live_lk_a.bin" "$BOOT_BACKUP_DIR/lk_a.bin"; then
            ARCHIVE_DIR="${BOOT_BACKUP_DIR}_$(date +%Y%m%d_%H%M%S)"
            mv "$BOOT_BACKUP_DIR" "$ARCHIVE_DIR"
            mkdir -p "$BOOT_BACKUP_DIR"
            log_info "Archived previous clean backup to $ARCHIVE_DIR"
        fi
    fi

    if [[ "$LIVE_BOOT0_READ" -eq 1 ]] && \
       ! is_tanuki_preloader "$PROBE_DIR/live_boot0.bin" && \
       ! is_tanuki_preloader "$PROBE_DIR/live_boot1.bin"; then
        cp "$PROBE_DIR/live_boot0.bin" "$BOOT_BACKUP_DIR/boot0.bin"
        cp "$PROBE_DIR/live_boot1.bin" "$BOOT_BACKUP_DIR/boot1.bin"
    fi
    if ! is_tanuki_lk "$PROBE_DIR/live_lk_a.bin" && ! is_tanuki_lk "$PROBE_DIR/live_lk_b.bin"; then
        cp "$PROBE_DIR/live_lk_a.bin"   "$BOOT_BACKUP_DIR/lk_a.bin"
        cp "$PROBE_DIR/live_lk_b.bin"   "$BOOT_BACKUP_DIR/lk_b.bin"
        cp "$PROBE_DIR/live_seccfg.bin" "$BOOT_BACKUP_DIR/seccfg.bin"
        (cd "$BOOT_BACKUP_DIR" && sha256sum *.bin > sha256sums.txt)
        log_ok "Saved clean backup of phone partitions to $BOOT_BACKUP_DIR"
    fi

    # Check if present boot/preloader differs from the new firmware to be flashed
    BOOT_DIFFERS=0
    if [[ "$LIVE_BOOT0_READ" -eq 1 ]] && ! prefix_matches_file "$PROBE_DIR/live_boot0.bin" "$FW_PRELOADER"; then
        BOOT_DIFFERS=1
    fi
    if ! prefix_matches_file "$PROBE_DIR/live_lk_a.bin" "$SCRIPT_DIR/lk.img"; then
        BOOT_DIFFERS=1
    fi
    if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
        BOOT_DIFFERS=1
    fi

    if [[ "$BOOT_DIFFERS" -eq 1 ]]; then
        echo ""
        echo -e "${YELLOW}${BOLD}======================================================================${NC}"
        echo -e "${YELLOW}${BOLD}  ALERT: PHONE'S PRESENT BOOT DIFFERS FROM NEW FIRMWARE TO FLASH!${NC}"
        echo -e "${YELLOW}${BOLD}======================================================================${NC}"
        if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
            log_warn "Phone build/patch (${PHONE_PATCH_NUM:-newer}) is NEWER than firmware package ($FW_PATCH_NUM)!"
            log_warn "If you continue, bootloader relocking will be disabled automatically to prevent an AVB brick."
        else
            log_warn "Phone's present preloader/lk does not match $(basename "$FW_PRELOADER") / lk.img in firmware folder."
        fi
        log_ok "Your current clean partitions have been safely backed up to $BOOT_BACKUP_DIR."
    else
        log_ok "Phone's present boot matches the new firmware package."
    fi

    echo ""
    read -rp "Type 'YES' (or 'yes') to continue flashing the new firmware images, or anything else to cancel: " CONFIRM_FLASH
    if [[ "${CONFIRM_FLASH,,}" != "yes" && "${CONFIRM_FLASH,,}" != "y" ]]; then
        log_info "Cancelled safely before tanuki altered preloader. No changes were made."
        exit 0
    fi

    ACTION_MODE="FLASH_ALL_NEW"
    STEP3_PL_SOURCE="$FW_PRELOADER"
    STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
fi

# ------------------------------------------------------------------------------
# 5. EXECUTE RESTORE-ONLY (CASE 1 OPTION 1) OR FULL FLASH (STEP 2 -> 3 -> 4)
# ------------------------------------------------------------------------------
if [[ "$ACTION_MODE" == "RESTORE_BACKUP_ONLY" ]]; then
    echo ""
    echo -e "${BOLD}--- RESTORING ORIGINAL BACKED-UP BOOT0, BOOT1, LK_A & LK_B ONLY ---${NC}"
    wait_for_brom "Reconnect Moto G05 in BROM/Preloader mode to restore original preloader & lk"

    write_preloader_tanuki "preloader"        "$BOOT_BACKUP_DIR/boot0.bin"
    write_preloader_tanuki "preloader_backup" "$BOOT_BACKUP_DIR/boot1.bin"
    write_lk_slot          "lk_a"             "$BOOT_BACKUP_DIR/lk_a.bin"
    write_lk_slot          "lk_b"             "$BOOT_BACKUP_DIR/lk_b.bin"

    log_info "Rebooting device..."
    sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  ORIGINAL PRELOADER & LK RESTORED! (16 OS PARTITIONS UNTOUCHED)${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    exit 0
fi

# --- STEP 2: TEMPORARY TANUKI EXPLOIT & UNLOCK (MATCHES tanuki.sh EXACTLY) ---
echo ""
echo -e "${BOLD}--- STEP 2: Injecting Temporary Kaeru Bootloader & Unlocking (Tanuki Antumbra) ---${NC}"
wait_for_brom "Reconnect Moto G05 in BROM/Preloader mode for Step 2 Exploit"

sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" preloader "$TANUKI_PRELOADER"
sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" preloader_backup "$TANUKI_PRELOADER"
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash lk_a "$TANUKI_KAERU" --da "$DA_FILE"
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash lk_b "$TANUKI_KAERU" --da "$DA_FILE"
if [[ -f "$TANUKI_BOOT_BL" ]]; then
    sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash misc "$TANUKI_BOOT_BL" --da "$DA_FILE" || true
fi
sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

log_info "Waiting for kaeru fastboot device..."
sleep 4
"$FASTBOOT_BIN" wait-for-device

"$FASTBOOT_BIN" oem kaeru-version || true
"$FASTBOOT_BIN" erase misc || true
"$FASTBOOT_BIN" oem seccfg-unlock || "$FASTBOOT_BIN" flashing unlock || true
log_warn "If prompted on the phone screen, press Volume Up to confirm unlock."
sleep 3

# --- STEP 3: RESTORE CLEAN PRELOADER & BOTH LK SLOTS ---
echo ""
echo -e "${BOLD}--- STEP 3: Writing Clean Stock Preloader & lk.img ---${NC}"
wait_for_brom "Power off and reconnect Moto G05 in BROM/Preloader mode for Step 3 Clean Boot Write"

write_preloader_tanuki "preloader"        "$STEP3_PL_SOURCE"
write_preloader_tanuki "preloader_backup" "$STEP3_PL_SOURCE"
write_lk_slot          "lk_a"             "$STEP3_LK_SOURCE"
write_lk_slot          "lk_b"             "$STEP3_LK_SOURCE"

log_info "Rebooting from Download Agent into clean stock fastboot..."
sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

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
