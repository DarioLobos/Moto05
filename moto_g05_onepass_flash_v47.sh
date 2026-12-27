#!/usr/bin/env bash
# ==============================================================================
# Motorola Moto G05 (lamu / XT2523-2) One-Pass Flash & Backup Utility v46
# Platform: Offline Linux Mint (MediaTek MT6768 / Helio G81 Extreme)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TANUKI_BIN_DIR="$SCRIPT_DIR/tanuki/bin"
ANTUMBRA_NEW="$TANUKI_BIN_DIR/antumbra"
ANTUMBRA_TANUKI="$TANUKI_BIN_DIR/antumbra_tanuki"

DA_PRIMARY="$SCRIPT_DIR/DA_BR.bin"
DA_FALLBACK="$SCRIPT_DIR/DA_A15_lamu_v1.bin"
DA_FILE=""

BACKUP_DIR="$SCRIPT_DIR/backup_full_phone"
FIRMWARE_DIR="$SCRIPT_DIR/firmware"

# Partition sets
CRITICAL_2_PARTITIONS=("nvram" "nvdata")
OS_16_PARTITIONS=(
    "boot" "dtbo" "vendor_boot" "init_boot"
    "logo" "modem" "spmfw" "scp" "sspm" "gz" "tee"
    "vbmeta" "vbmeta_system" "vbmeta_vendor" "elabel" "super"
)
ALL_18_PARTITIONS=("${CRITICAL_2_PARTITIONS[@]}" "${OS_16_PARTITIONS[@]}")

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $1"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $1"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }

# ------------------------------------------------------------------------------
# Environment & Binary Auto-Detection
# ------------------------------------------------------------------------------
init_environment() {
    if [[ -d "$TANUKI_BIN_DIR" ]]; then
        export PATH="$TANUKI_BIN_DIR:$PATH"
    fi

    if [[ ! -x "$ANTUMBRA_NEW" ]]; then
        ANTUMBRA_NEW="$(command -v antumbra 2>/dev/null || true)"
    fi
    if [[ ! -x "$ANTUMBRA_TANUKI" ]]; then
        ANTUMBRA_TANUKI="$(command -v antumbra_tanuki 2>/dev/null || echo "$ANTUMBRA_NEW")"
    fi

    if [[ -z "$ANTUMBRA_NEW" || ! -x "$ANTUMBRA_NEW" ]]; then
        log_err "antumbra binary not found in $TANUKI_BIN_DIR or PATH."
        exit 1
    fi

    if [[ -f "$DA_PRIMARY" ]]; then
        DA_FILE="$DA_PRIMARY"
        log_info "Using primary patched DA: $DA_FILE"
    elif [[ -f "$DA_FALLBACK" ]]; then
        DA_FILE="$DA_FALLBACK"
        log_warn "Primary DA_BR.bin not found; falling back to: $DA_FILE"
    else
        log_err "Neither DA_BR.bin nor DA_A15_lamu_v1.bin found in $SCRIPT_DIR."
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# BROM Connection & 0x0E8D / 0x2000 Handshake Guard
# ------------------------------------------------------------------------------
prompt_power_off_reconnect() {
    echo ""
    log_warn "ACTION REQUIRED: Disconnect USB cable, completely POWER OFF the Moto G05,"
    log_warn "wait 5 seconds, then hold Volume Up + Volume Down while plugging USB back in."
    sleep 5
}

catch_0e8d() {
    local max_wait=60
    local elapsed=0
    log_info "Waiting for MediaTek BROM/Preloader USB device (0e8d:0003 or 0e8d:2000)..."
    while (( elapsed < max_wait )); do
        if lsusb 2>/dev/null | grep -qiE "0e8d:(0003|2000)"; then
            log_ok "MediaTek BROM/Preloader interface detected."
            return 0
        fi
        sleep 1
        ((elapsed++))
    done
    log_err "Timed out waiting for MediaTek 0e8d USB device."
    return 1
}

# ------------------------------------------------------------------------------
# Pure Native Linux GFH FILE_INFO Parser for Preloader Payload
# Replaces inline python3 parser using grep, od, dd, head, tail, stat
# ------------------------------------------------------------------------------
prepare_preloader_payload() {
    local src_preloader="$1"
    local out_payload="$2"

    if [[ ! -f "$src_preloader" ]]; then
        log_err "Source preloader not found: $src_preloader"
        return 1
    fi

    local file_size
    file_size=$(stat -c%s "$src_preloader")

    # Search for ASCII "FILE_INFO" magic header in the binary
    local match_line
    match_line=$(grep -abo "FILE_INFO" "$src_preloader" | head -n 1 || true)

    if [[ -z "$match_line" ]]; then
        log_warn "GFH FILE_INFO header not found in $src_preloader; copying raw file."
        cp -f "$src_preloader" "$out_payload"
        return 0
    fi

    local magic_offset="${match_line%%:*}"
    # GFH_FILE_INFO_v1 structure:
    # +0x00: GFH_HDR (Magic 3B + Type 1B + Size 2B + MagicVer 2B = 8B)
    # +0x08: Identifier "FILE_INFO\0\0\0" (12B) -> starts at magic_offset
    # +0x14: FileVersion (4B) -> magic_offset + 12
    # +0x18: FileType (2B) -> magic_offset + 16
    # +0x1A: FlashDev (1B) -> magic_offset + 18
    # +0x1B: SigType (1B) -> magic_offset + 19
    # +0x1C: LoadAddr (4B) -> magic_offset + 20
    # +0x20: FileLen (4B) -> magic_offset + 24
    # +0x24: MaxSize (4B) -> magic_offset + 28
    # +0x28: ContentOffset (4B) -> magic_offset + 32
    local gfh_base=$(( magic_offset - 8 ))
    local file_len_offset=$(( magic_offset + 24 ))
    local content_off_offset=$(( magic_offset + 32 ))

    if (( gfh_base < 0 || content_off_offset + 4 > file_size )); then
        log_err "Invalid GFH header bounds at offset $magic_offset"
        return 1
    fi

    # Read 32-bit unsigned little-endian FileLen and ContentOffset via od
    local payload_len content_offset
    payload_len=$(dd if="$src_preloader" bs=1 skip="$file_len_offset" count=4 2>/dev/null | od -An -tu4 | tr -d ' \n')
    content_offset=$(dd if="$src_preloader" bs=1 skip="$content_off_offset" count=4 2>/dev/null | od -An -tu4 | tr -d ' \n')

    if [[ -z "$payload_len" || "$payload_len" -eq 0 ]]; then
        log_err "Parsed zero FileLen from GFH FILE_INFO."
        return 1
    fi

    local total_extract=$(( gfh_base + payload_len ))
    if (( total_extract > file_size )); then
        log_warn "GFH FileLen ($payload_len) exceeds file size ($file_size); clamping to EOF."
        payload_len=$(( file_size - gfh_base ))
    fi

    log_info "GFH FILE_INFO parsed: base=${gfh_base}, len=${payload_len}, content_offset=${content_offset}"
    dd if="$src_preloader" of="$out_payload" bs=1 skip="$gfh_base" count="$payload_len" status=none
    log_ok "Prepared clean preloader payload: $out_payload ($(stat -c%s "$out_payload") bytes)"
}

# ------------------------------------------------------------------------------
# Full 18-Partition Backup & Verification (nvram, nvdata + 16 OS partitions)
# ------------------------------------------------------------------------------
check_backup_free_space() {
    local target_dir="$1"
    mkdir -p "$target_dir"
    # Require at least 12 GB (12 * 1024 * 1024 KB = 12582912 KB)
    local required_kb=12582912
    local avail_kb
    avail_kb=$(df -Pk "$target_dir" | tail -n 1 | awk '{print $4}')

    if [[ -z "$avail_kb" ]] || (( avail_kb < required_kb )); then
        log_err "Insufficient disk space in $target_dir. Required: 12 GB (${required_kb} KB), Available: ${avail_kb:-0} KB."
        return 1
    fi
    log_ok "Disk space check passed: $(( avail_kb / 1024 / 1024 )) GB available (>= 12 GB required)."
}

backup_critical_2_partitions() {
    mkdir -p "$BACKUP_DIR"
    for part in "${CRITICAL_2_PARTITIONS[@]}"; do
        log_info "Backing up critical partition: $part"
        "$ANTUMBRA_NEW" upload --da "$DA_FILE" "$part" "$BACKUP_DIR/${part}.img"
    done
}

backup_full_16_os_partitions() {
    check_backup_free_space "$BACKUP_DIR"
    for part in "${OS_16_PARTITIONS[@]}"; do
        log_info "Backing up OS partition: $part"
        "$ANTUMBRA_NEW" upload --da "$DA_FILE" "$part" "$BACKUP_DIR/${part}.img"
    done

    log_info "Generating sha256sums.txt for all 18 backed-up partitions..."
    (
        cd "$BACKUP_DIR"
        rm -f sha256sums.txt
        for part in "${ALL_18_PARTITIONS[@]}"; do
            if [[ ! -s "${part}.img" ]]; then
                log_err "Missing or empty backup image: ${part}.img"
                exit 1
            fi
            sha256sum "${part}.img" >> sha256sums.txt
        done
    )
    log_ok "Full 18-partition backup and sha256sums.txt completed in $BACKUP_DIR."
}

verify_full_18_backup_or_abort() {
    log_info "Verifying full 18-partition backup integrity in $BACKUP_DIR..."
    if [[ ! -d "$BACKUP_DIR" ]]; then
        log_err "Backup directory $BACKUP_DIR does not exist. Aborting restore."
        exit 1
    fi

    if [[ ! -f "$BACKUP_DIR/sha256sums.txt" ]]; then
        log_err "Missing $BACKUP_DIR/sha256sums.txt. Cannot verify integrity. Aborting restore."
        exit 1
    fi

    for part in "${ALL_18_PARTITIONS[@]}"; do
        local img_path="$BACKUP_DIR/${part}.img"
        if [[ ! -s "$img_path" ]]; then
            log_err "Backup verification failed: missing or zero-byte file $img_path. Aborting restore."
            exit 1
        fi
        if ! grep -qE "[[:space:]]+\*?${part}\.img$" "$BACKUP_DIR/sha256sums.txt"; then
            log_err "Backup verification failed: ${part}.img not listed in sha256sums.txt. Aborting restore."
            exit 1
        fi
    done

    if ! (cd "$BACKUP_DIR" && sha256sum -c sha256sums.txt); then
        log_err "SHA-256 checksum verification failed! Aborting restore to prevent bricking."
        exit 1
    fi

    log_ok "All 18 partition images verified intact via SHA-256."
}

restore_full_18_backup() {
    verify_full_18_backup_or_abort
    prompt_power_off_reconnect
    catch_0e8d
    for part in "${ALL_18_PARTITIONS[@]}"; do
        log_info "Restoring partition: $part"
        "$ANTUMBRA_NEW" download --da "$DA_FILE" "$part" "$BACKUP_DIR/${part}.img"
    done
    log_ok "All 18 partitions restored successfully."
}

# ------------------------------------------------------------------------------
# 5-Step Tanuki / Kaeru Injection & Bootloader Unlock
# ------------------------------------------------------------------------------
run_tanuki_kaeru_5step() {
    log_info "Starting 5-step Tanuki / Kaeru bootloader chain..."

    # Step 1: BROM handshake & DA load
    log_info "[Step 1/5] Connecting to BROM and loading DA..."
    "$ANTUMBRA_TANUKI" connect --da "$DA_FILE"

    # Step 2: Backup critical nvram & nvdata before touching seccfg
    log_info "[Step 2/5] Backing up critical nvram & nvdata..."
    backup_critical_2_partitions

    # Step 3: Inject Tanuki exploit payload
    log_info "[Step 3/5] Injecting Tanuki BROM/DA payload..."
    "$ANTUMBRA_TANUKI" tanuki --da "$DA_FILE"

    # Step 4: Load Kaeru transient unlocked LK into RAM
    log_info "[Step 4/5] Booting Kaeru transient unlocked bootloader..."
    "$ANTUMBRA_TANUKI" kaeru --da "$DA_FILE"

    # Step 5: Wait for fastboot and unlock seccfg
    log_info "[Step 5/5] Waiting for Kaeru fastboot interface..."
    local fb_wait=0
    while ! fastboot devices 2>/dev/null | grep -q "fastboot"; do
        sleep 1
        ((fb_wait++))
        if (( fb_wait >= 45 )); then
            log_err "Timed out waiting for Kaeru fastboot device."
            exit 1
        fi
    done

    log_info "Unlocking bootloader via fastboot (oem seccfg-unlock with flashing unlock fallback)..."
    if ! fastboot oem seccfg-unlock 2>/dev/null; then
        log_warn "fastboot oem seccfg-unlock failed or unsupported; trying fastboot flashing unlock..."
        fastboot flashing unlock || log_warn "Unlock command returned non-zero; Kaeru transient unlock remains active."
    fi
    log_ok "5-step Tanuki / Kaeru chain complete. Bootloader unlocked."
}

# ------------------------------------------------------------------------------
# Anti-Rollback Security Patch Date Guard
# ------------------------------------------------------------------------------
check_anti_rollback_guard() {
    local target_spl="$1"
    local current_spl
    current_spl=$(fastboot getvar version-os-patch 2>&1 | awk -F': ' '/version-os-patch/{print $2}' | tr -d '\r\n' || true)

    if [[ -n "$current_spl" && -n "$target_spl" ]]; then
        local cur_num="${current_spl//-/}"
        local tgt_num="${target_spl//-/}"
        if [[ "$cur_num" =~ ^[0-9]+$ && "$tgt_num" =~ ^[0-9]+$ ]] && (( tgt_num < cur_num )); then
            log_err "ANTI-ROLLBACK BLOCK: Target patch date ($target_spl) is older than device patch date ($current_spl)!"
            exit 1
        fi
    fi
    log_ok "Anti-rollback security patch date check passed."
}

# ------------------------------------------------------------------------------
# Flash All 16 lamu OS Partitions via Fastboot (with super sparsechunk fallback)
# ------------------------------------------------------------------------------
flash_16_lamu_partitions() {
    if [[ ! -d "$FIRMWARE_DIR" ]]; then
        log_err "Firmware directory $FIRMWARE_DIR not found."
        exit 1
    fi

    local pkg_spl=""
    if [[ -f "$FIRMWARE_DIR/patch_date.txt" ]]; then
        pkg_spl=$(tr -d ' \r\n' < "$FIRMWARE_DIR/patch_date.txt")
    fi
    check_anti_rollback_guard "$pkg_spl"

    local raw_preloader="$FIRMWARE_DIR/preloader_lamu.bin"
    if [[ -f "$raw_preloader" ]]; then
        prepare_preloader_payload "$raw_preloader" "$FIRMWARE_DIR/preloader_payload.bin"
    fi

    for part in "${OS_16_PARTITIONS[@]}"; do
        if [[ "$part" == "super" ]]; then
            if [[ -f "$FIRMWARE_DIR/super.img" ]]; then
                log_info "Flashing unified super.img..."
                fastboot flash super "$FIRMWARE_DIR/super.img"
            else
                shopt -s nullglob
                local chunks=("$FIRMWARE_DIR"/super.img_sparsechunk.*)
                shopt -u nullglob
                if (( ${#chunks[@]} > 0 )); then
                    log_info "Flashing ${#chunks[@]} super sparsechunks..."
                    for chunk in "${chunks[@]}"; do
                        fastboot flash super "$chunk"
                    done
                else
                    log_err "Neither super.img nor super.img_sparsechunk.* found in $FIRMWARE_DIR."
                    exit 1
                fi
            fi
        else
            local img_file="$FIRMWARE_DIR/${part}.img"
            if [[ ! -f "$img_file" ]]; then
                log_err "Missing required firmware image: $img_file"
                exit 1
            fi
            log_info "Flashing $part..."
            fastboot flash "$part" "$img_file"
        fi
    done

    log_ok "All 16 lamu OS partitions flashed successfully."
}

# ------------------------------------------------------------------------------
# Option [2]: Lock Back Phone (Blocks Locking on Kaeru)
# ------------------------------------------------------------------------------
lock_back_phone() {
    log_info "Checking fastboot environment before relocking bootloader..."
    if ! fastboot devices 2>/dev/null | grep -q "fastboot"; then
        log_err "No device detected in fastboot mode."
        exit 1
    fi

    local product_var is_kaeru
    product_var=$(fastboot getvar all 2>&1 || true)
    if echo "$product_var" | grep -qi "kaeru"; then
        log_err "SAFETY BLOCK: Kaeru transient bootloader detected! Relocking while Kaeru is active will brick the device."
        log_err "Reboot into stock LK fastboot first before running Option [2]."
        exit 1
    fi

    log_warn "Relocking bootloader on stock LK..."
    if ! fastboot oem seccfg-lock 2>/dev/null; then
        fastboot flashing lock
    fi
    log_ok "Bootloader locked."
}

# ------------------------------------------------------------------------------
# Regex-Filtered Menu Prompt
# ------------------------------------------------------------------------------
prompt_choice() {
    local choice=""
    while true; do
        echo ""
        echo "=================================================================="
        echo " Moto G05 (lamu / XT2523-2) One-Pass Flash & Backup Menu (v46)"
        echo "=================================================================="
        echo "  [1] One-Pass Full Backup (18 partitions) + Kaeru Unlock + Flash 16 OS"
        echo "  [2] Only lock back phone (blocks locking on Kaeru)"
        echo "  [3] Backup Full 18 Partitions Only (nvram, nvdata + 16 OS)"
        echo "  [4] Verify & Restore Full 18-Partition Backup (backup_full_phone/)"
        echo "  [0] Exit"
        echo "=================================================================="
        read -rp "Select an option [0-4]: " choice
        if [[ "$choice" =~ ^[0-4]$ ]]; then
            echo "$choice"
            return 0
        fi
        log_warn "Invalid selection '$choice'. Please enter a digit between 0 and 4."
    done
}

# ------------------------------------------------------------------------------
# Main Execution Flow
# ------------------------------------------------------------------------------
main() {
    init_environment
    local selection
    selection=$(prompt_choice)

    case "$selection" in
        1)
            prompt_power_off_reconnect
            catch_0e8d
            backup_critical_2_partitions
            backup_full_16_os_partitions
            run_tanuki_kaeru_5step
            flash_16_lamu_partitions
            log_ok "One-pass backup, unlock, and flash completed. Bootloader remains unlocked by default."
            ;;
        2)
            lock_back_phone
            ;;
        3)
            prompt_power_off_reconnect
            catch_0e8d
            backup_critical_2_partitions
            backup_full_16_os_partitions
            ;;
        4)
            restore_full_18_backup
            ;;
        0)
            log_info "Exiting."
            exit 0
            ;;
    esac
}

main "$@"
