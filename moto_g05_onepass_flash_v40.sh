#!/usr/bin/env bash
# ==============================================================================
# Moto G05 (lamu / XT2523-2) One-Pass Safe Flash & Recovery Script — v40
# ==============================================================================
# Preserves all v39 functionality without erasing anything, and adds:
#   1. Full 18-Partition Backup Creation on Clean Phone (with ~8-12 GB space check)
#   2. Strict 18-File Verification Helper (aborts & lists any missing/corrupt files)
#   3. Full 18-Partition Restore Option in both CASE 1 and CASE 2 menus
#   4. Clean-phone CASE 2 menu: Restore Backup, Flash New Image, Lock Back Phone, Cancel
# ==============================================================================

set -u
set -o pipefail

SCRIPT_VER="v40"
WORK_DIR="$(pwd)"
BACKUP_BOOT_DIR="$WORK_DIR/backup_original_preloader"
BACKUP_FULL_DIR="$WORK_DIR/backup_full_phone"
TANUKI_DIR="$WORK_DIR/tanuki"
FIRMWARE_DIR="$WORK_DIR"

# Binaries & Download Agents (v37-v39 verified paths)
ANTUMBRA_NEW=""
for candidate in "$WORK_DIR/antumbra" "$TANUKI_DIR/bin/antumbra" "$(command -v antumbra 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
        ANTUMBRA_NEW="$candidate"
        break
    fi
done

DA_PRIMARY=""
for da_cand in "$TANUKI_DIR/bin/DA_BR.bin" "$WORK_DIR/DA_BR.bin" "$WORK_DIR/DA_A15_lamu_v1.bin"; do
    if [[ -f "$da_cand" ]]; then
        DA_PRIMARY="$da_cand"
        break
    fi
done

DA_LAMU=""
for da_cand in "$WORK_DIR/DA_A15_lamu_v1.bin" "$TANUKI_DIR/bin/DA_BR.bin" "$WORK_DIR/DA_BR.bin"; do
    if [[ -f "$da_cand" ]]; then
        DA_LAMU="$da_cand"
        break
    fi
done

FASTBOOT_BIN="$(command -v fastboot 2>/dev/null || true)"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# 16 OS Partitions (plus boot0/preloader & lk = 18 total partitions)
OS_PARTITIONS=(
    "boot"
    "dtbo"
    "init_boot"
    "vendor_boot"
    "vbmeta"
    "vbmeta_system"
    "vbmeta_vendor"
    "super"
    "userdata"
    "metadata"
    "md1img"
    "spmfw"
    "scp"
    "sspm"
    "dpm"
    "mcupm"
)

# ==============================================================================
# Helper Functions (v39 Preserved + v40 Additions)
# ==============================================================================

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*"; }

read_choice() {
    local prompt_text="$1"
    local valid_regex="$2"
    local ans=""
    while true; do
        read -r -p "$prompt_text" ans
        ans="$(echo "$ans" | tr -d '[:space:]')"
        if [[ "$ans" =~ $valid_regex ]]; then
            echo "$ans"
            return 0
        fi
        echo -e "${YELLOW}Invalid input. Please enter a valid option matching: $valid_regex${NC}" >&2
    done
}

check_prerequisites() {
    log_info "Checking local tools and environment ($SCRIPT_VER)..."
    if [[ -z "$ANTUMBRA_NEW" ]]; then
        log_err "antumbra binary not found or not executable in $WORK_DIR or $TANUKI_DIR/bin/."
        exit 1
    fi
    if [[ -z "$DA_PRIMARY" ]]; then
        log_err "Download Agent (DA_BR.bin / DA_A15_lamu_v1.bin) not found."
        exit 1
    fi
    if [[ -z "$FASTBOOT_BIN" ]]; then
        log_err "fastboot not found in PATH. Please install android-tools-fastboot."
        exit 1
    fi
    log_ok "Using antumbra: $ANTUMBRA_NEW"
    log_ok "Using primary DA: $DA_PRIMARY"
    log_ok "Using fastboot: $FASTBOOT_BIN"
}

wait_for_brom() {
    local step_desc="${1:-MediaTek BROM/Preloader}"
    echo ""
    echo -e "${BOLD}=== USB BROM / Preloader Connection ($step_desc) ===${NC}"
    echo "1. Ensure the phone is completely POWERED OFF."
    echo "2. Unplug the USB cable and wait 5 full seconds."
    echo "3. Plug the USB cable into the phone (do NOT hold buttons unless prompted)."
    echo ""
    local start_ts
    start_ts=$(date +%s)
    local timeout_sec=90
    while true; do
        if lsusb 2>/dev/null | grep -qiE "0e8d:(0003|2000|2001)"; then
            log_ok "MediaTek device (0e8d) detected on USB!"
            sleep 1
            return 0
        fi
        local now_ts
        now_ts=$(date +%s)
        if (( now_ts - start_ts >= timeout_sec )); then
            log_err "Timed out after ${timeout_sec}s waiting for MediaTek BROM/Preloader (0e8d)."
            local retry
            retry=$(read_choice "Retry waiting for USB connection? [YES/NO]: " "^(YES|NO)$")
            if [[ "$retry" == "YES" ]]; then
                start_ts=$(date +%s)
            else
                return 1
            fi
        fi
        sleep 0.5
    done
}

wait_for_fastboot() {
    local timeout_sec="${1:-60}"
    log_info "Polling for fastboot device (timeout: ${timeout_sec}s)..."
    local start_ts
    start_ts=$(date +%s)
    while true; do
        local fb_out
        fb_out=$("$FASTBOOT_BIN" devices 2>/dev/null || true)
        if [[ -n "$fb_out" ]]; then
            local serial
            serial=$(echo "$fb_out" | awk 'NR==1{print $1}')
            if [[ -z "$serial" || "$serial" == *"?"* ]]; then
                log_err "Unrecognized or unauthorized fastboot device detected: $fb_out"
                log_err "Aborting safely to protect device."
                return 1
            fi
            log_ok "Fastboot device connected: $serial"
            return 0
        fi
        local now_ts
        now_ts=$(date +%s)
        if (( now_ts - start_ts >= timeout_sec )); then
            log_err "Timed out waiting for fastboot device."
            return 1
        fi
        sleep 1
    done
}

# Trim MediaTek GFH FILE_INFO header if raw boot0/boot1 dump exceeds standard payload alignment
trim_gfh_if_needed() {
    local infile="$1"
    local outfile="$2"
    if [[ ! -f "$infile" ]]; then
        return 1
    fi
    python3 - "$infile" "$outfile" <<'PY'
import sys
inp, outp = sys.argv[1], sys.argv[2]
data = open(inp, "rb").read()
idx = data.find(b"MMM\x01\x38\x00\x00\x00FILE_INFO")
if idx > 0 and idx < 0x10000:
    open(outp, "wb").write(data[idx:])
else:
    open(outp, "wb").write(data)
PY
}

is_tanuki_signature_present() {
    local file="$1"
    [[ -f "$file" ]] || return 1
    if grep -a -qiE "tanuki|kaeru|penumbra" "$file" 2>/dev/null; then
        return 0
    fi
    return 1
}

verify_boot_file_integrity() {
    local f="$1"
    local min_bytes="${2:-65536}"
    [[ -f "$f" ]] || return 1
    local sz
    sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
    (( sz >= min_bytes )) || return 1
    if is_tanuki_signature_present "$f"; then
        return 2
    fi
    return 0
}

# ==============================================================================
# v40 NEW: Strict 18-Partition Backup Verification & Abort Helper
# ==============================================================================
verify_full_18_backup_or_abort() {
    log_info "Running strict verification on all 18 backup partition files..."
    local missing_or_corrupt=()

    # 1. Check the 4 required boot/bootloader files in backup_original_preloader/
    local boot_files=("boot0.bin" "boot1.bin" "lk_a.bin" "lk_b.bin")
    for bf in "${boot_files[@]}"; do
        local fpath="$BACKUP_BOOT_DIR/$bf"
        if [[ ! -f "$fpath" ]]; then
            missing_or_corrupt+=("MISSING: backup_original_preloader/$bf")
        else
            local sz
            sz=$(stat -c%s "$fpath" 2>/dev/null || echo 0)
            if (( sz < 65536 )); then
                missing_or_corrupt+=("CORRUPT (<64KB): backup_original_preloader/$bf (${sz} bytes)")
            elif is_tanuki_signature_present "$fpath"; then
                missing_or_corrupt+=("CONTAMINATED (tanuki signature): backup_original_preloader/$bf")
            fi
        fi
    done

    # 2. Check all 16 OS partition .img files in backup_full_phone/
    for part in "${OS_PARTITIONS[@]}"; do
        local ipath="$BACKUP_FULL_DIR/${part}.img"
        if [[ ! -f "$ipath" ]]; then
            missing_or_corrupt+=("MISSING: backup_full_phone/${part}.img")
        else
            local sz
            sz=$(stat -c%s "$ipath" 2>/dev/null || echo 0)
            if (( sz <= 0 )); then
                missing_or_corrupt+=("CORRUPT (0 bytes): backup_full_phone/${part}.img")
            fi
        fi
    done

    if (( ${#missing_or_corrupt[@]} > 0 )); then
        echo ""
        log_err "=================================================================="
        log_err "ABORTING FULL 18-PARTITION RESTORE: Missing or corrupted files!"
        log_err "=================================================================="
        for item in "${missing_or_corrupt[@]}"; do
            echo -e "  ${RED}✘${NC} $item"
        done
        echo ""
        log_err "No changes were made to your phone. Fix or re-create the backup first."
        exit 1
    fi

    log_ok "All 18 backup files verified (4 boot/bootloader files + 16 OS images)!"
}

# ==============================================================================
# v40 NEW: Full 16-OS Partition Dump with ~8-12 GB Free Space Check
# ==============================================================================
backup_full_16_os_partitions() {
    echo ""
    echo -e "${BOLD}=== Optional Full 18-Partition Phone Backup ===${NC}"
    echo "Your 5 critical boot/bootloader files are safely saved in:"
    echo "  $BACKUP_BOOT_DIR"
    echo ""
    echo "You can also dump all 16 OS partitions (boot, dtbo, super, etc.) into:"
    echo "  $BACKUP_FULL_DIR"
    echo -e "${YELLOW}Storage Required: ~8–12 GB of free disk space.${NC}"
    echo ""

    # Display df -h for the target filesystem
    df -h "$WORK_DIR"
    echo ""

    # Check available space in KB (require at least 12 GB = 12582912 KB)
    local avail_kb
    avail_kb=$(df -Pk "$WORK_DIR" | awk 'NR==2 {print $4}')
    local req_kb=12582912
    local avail_gb
    avail_gb=$(awk "BEGIN {printf \"%.2f\", $avail_kb / 1048576}")

    if (( avail_kb < req_kb )); then
        log_warn "Low disk space detected: ${avail_gb} GB available (12.00 GB recommended)."
        local low_ans
        low_ans=$(read_choice "Continue full 16-OS backup anyway? [YES/NO]: " "^(YES|NO)$")
        if [[ "$low_ans" != "YES" ]]; then
            log_info "Skipping full 16-OS backup due to low storage."
            return 0
        fi
    else
        log_ok "Disk space check passed: ${avail_gb} GB available."
    fi

    local do_full
    do_full=$(read_choice "Back up all 16 OS partitions now via antumbra? [YES/NO]: " "^(YES|NO)$")
    if [[ "$do_full" != "YES" ]]; then
        log_info "Skipping full 16-OS partition backup."
        return 0
    fi

    mkdir -p "$BACKUP_FULL_DIR"
    log_info "Dumping all 16 OS partitions into $BACKUP_FULL_DIR ..."

    for part in "${OS_PARTITIONS[@]}"; do
        local out_img="$BACKUP_FULL_DIR/${part}.img"
        log_info "Reading partition '${part}' -> ${part}.img ..."
        if ! "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read "$part" "$out_img"; then
            # Try slotted _a fallback if non-slotted read fails
            log_warn "Direct read of '${part}' failed; trying '${part}_a'..."
            if ! "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read "${part}_a" "$out_img"; then
                log_err "Failed to dump partition '${part}' via antumbra."
                return 1
            fi
        fi
        local sz
        sz=$(stat -c%s "$out_img" 2>/dev/null || echo 0)
        if (( sz <= 0 )); then
            log_err "Dumped file ${part}.img is 0 bytes!"
            return 1
        fi
        log_ok "Saved ${part}.img (${sz} bytes)"
    done

    (cd "$BACKUP_FULL_DIR" && sha256sum *.img > sha256sums.txt)
    log_ok "Full 16-OS partition backup complete! Manifest saved to $BACKUP_FULL_DIR/sha256sums.txt"
    return 0
}

# ==============================================================================
# v39 Preserved: Startup Lock-Only Routine (Option [2] at Startup / Clean Menu)
# ==============================================================================
run_only_lock_back_phone() {
    echo ""
    echo -e "${BOLD}=== Lock Back Already Flashed & Tested Phone ===${NC}"
    echo "This will enter Fastboot mode and lock the bootloader (fastboot flashing lock)."
    echo -e "${YELLOW}WARNING: Locking the bootloader performs a factory data reset and requires stock signed firmware.${NC}"
    local confirm_lock
    confirm_lock=$(read_choice "Type LOCK to proceed, or CANCEL to abort: " "^(LOCK|CANCEL)$")
    if [[ "$confirm_lock" != "LOCK" ]]; then
        log_info "Bootloader lock aborted by user."
        return 0
    fi

    echo ""
    echo "Enter Fastboot mode manually now:"
    echo "1. Ensure the phone is completely POWERED OFF."
    echo "2. Wait 5 full seconds."
    echo "3. Hold VOLUME UP + POWER until Fastboot mode appears, then connect USB."
    echo ""

    if ! wait_for_fastboot 90; then
        log_err "Could not detect phone in Fastboot mode. Aborting lock."
        return 1
    fi

    log_info "Sending bootloader lock command..."
    if "$FASTBOOT_BIN" flashing lock; then
        log_ok "Lock command sent! Confirm on the phone screen using Volume/Power keys if prompted."
    else
        log_err "fastboot flashing lock failed."
        return 1
    fi
}

# ==============================================================================
# v39 Preserved: Restore Only the 4 Preload/Boot Files (boot0, boot1, lk_a, lk_b)
# ==============================================================================
restore_only_4_boot_files() {
    echo ""
    echo -e "${BOLD}=== Restoring ONLY the 4 Backed-Up Boot/Preloader Files ===${NC}"
    local required_4=("boot0.bin" "boot1.bin" "lk_a.bin" "lk_b.bin")
    for rf in "${required_4[@]}"; do
        if ! verify_boot_file_integrity "$BACKUP_BOOT_DIR/$rf" 65536; then
            log_err "Backup file missing, corrupt, or tanuki-contaminated: $BACKUP_BOOT_DIR/$rf"
            exit 1
        fi
    done
    log_ok "Verified all 4 clean backup boot files in $BACKUP_BOOT_DIR."

    local tmp_b0="temp_restore_boot0.bin"
    local tmp_b1="temp_restore_boot1.bin"
    trim_gfh_if_needed "$BACKUP_BOOT_DIR/boot0.bin" "$tmp_b0"
    trim_gfh_if_needed "$BACKUP_BOOT_DIR/boot1.bin" "$tmp_b1"

    wait_for_brom "Restore boot0" || exit 1
    log_info "Writing clean boot0.bin to boot0..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot0 "$tmp_b0" || {
        log_warn "Direct boot0 write failed; retrying with $DA_LAMU..."
        "$ANTUMBRA_NEW" --da "$DA_LAMU" write boot0 "$tmp_b0" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    }
    log_ok "boot0 restored."

    wait_for_brom "Restore boot1" || exit 1
    log_info "Writing clean boot1.bin to boot1..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot1 "$tmp_b1" || {
        log_warn "Direct boot1 write failed; retrying with $DA_LAMU..."
        "$ANTUMBRA_NEW" --da "$DA_LAMU" write boot1 "$tmp_b1" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    }
    log_ok "boot1 restored."

    wait_for_brom "Restore lk_a" || exit 1
    log_info "Writing clean lk_a.bin to lk_a..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write lk_a "$BACKUP_BOOT_DIR/lk_a.bin" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    log_ok "lk_a restored."

    wait_for_brom "Restore lk_b" || exit 1
    log_info "Writing clean lk_b.bin to lk_b..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write lk_b "$BACKUP_BOOT_DIR/lk_b.bin" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    log_ok "lk_b restored."

    rm -f "$tmp_b0" "$tmp_b1"
    log_ok "All 4 original boot/preloader files restored! 16 OS partitions were left untouched."
}

# ==============================================================================
# Helper: Flash 16 OS Images via Fastboot (Supports both New Firmware & Full Backup)
# ==============================================================================
flash_16_os_via_fastboot() {
    local source_dir="$1"
    log_info "Flashing all 16 OS partitions via fastboot from: $source_dir"

    if ! wait_for_fastboot 90; then
        log_err "Fastboot device not detected. Aborting OS flash."
        return 1
    fi

    # Unlock bootloader while kaeru is active if currently locked
    log_info "Ensuring bootloader is unlocked via fastboot..."
    "$FASTBOOT_BIN" flashing unlock 2>/dev/null || true
    sleep 2

    for part in "${OS_PARTITIONS[@]}"; do
        local img_file="$source_dir/${part}.img"
        if [[ ! -f "$img_file" ]]; then
            log_err "Missing image file: $img_file"
            return 1
        fi
        log_info "Flashing ${part} (${img_file})..."
        # Try slotted _a and _b first, fall back to non-slotted
        if "$FASTBOOT_BIN" getvar "partition-type:${part}_a" 2>&1 | grep -qiE "raw|ext4|f2fs|erofs"; then
            "$FASTBOOT_BIN" flash "${part}_a" "$img_file" || return 1
            "$FASTBOOT_BIN" flash "${part}_b" "$img_file" 2>/dev/null || true
        else
            "$FASTBOOT_BIN" flash "$part" "$img_file" || return 1
        fi
        log_ok "Flashed ${part}."
    done

    log_ok "All 16 OS partitions flashed successfully via fastboot!"
    return 0
}

# ==============================================================================
# Core Pipeline: One-Pass Flash (New Stock Firmware OR Full 18-Partition Backup)
# ==============================================================================
run_onepass_18_partition_pipeline() {
    local mode="$1" # "NEW_FIRMWARE" or "FULL_BACKUP"
    local os_source_dir=""
    local boot0_src=""
    local boot1_src=""
    local lka_src=""
    local lkb_src=""

    if [[ "$mode" == "FULL_BACKUP" ]]; then
        verify_full_18_backup_or_abort
        os_source_dir="$BACKUP_FULL_DIR"
        boot0_src="$BACKUP_BOOT_DIR/boot0.bin"
        boot1_src="$BACKUP_BOOT_DIR/boot1.bin"
        lka_src="$BACKUP_BOOT_DIR/lk_a.bin"
        lkb_src="$BACKUP_BOOT_DIR/lk_b.bin"
        log_info "Starting FULL 18-PARTITION BACKUP RESTORE pipeline..."
    else
        os_source_dir="$FIRMWARE_DIR"
        # Locate stock preloader & lk in firmware directory
        for p_cand in "$FIRMWARE_DIR/preloader_emmc.img" "$FIRMWARE_DIR/preloader.img" "$FIRMWARE_DIR/preloader_lamu.bin" "$FIRMWARE_DIR/preloader_raw.img"; do
            if [[ -f "$p_cand" ]]; then
                boot0_src="$p_cand"
                boot1_src="$p_cand"
                break
            fi
        done
        if [[ -z "$boot0_src" ]]; then
            log_err "No stock preloader image found in $FIRMWARE_DIR."
            exit 1
        fi
        if [[ ! -f "$FIRMWARE_DIR/lk.img" ]]; then
            log_err "No stock lk.img found in $FIRMWARE_DIR."
            exit 1
        fi
        lka_src="$FIRMWARE_DIR/lk.img"
        lkb_src="$FIRMWARE_DIR/lk.img"

        # Verify all 16 new OS images exist before touching the phone
        for part in "${OS_PARTITIONS[@]}"; do
            if [[ ! -f "$os_source_dir/${part}.img" ]]; then
                log_err "Missing new firmware OS image: $os_source_dir/${part}.img"
                exit 1
            fi
        done
        log_info "Starting NEW 18-PARTITION STOCK FIRMWARE FLASH pipeline..."
    fi

    # --- STEP 2: Inject kaeru / tanuki payload to enter unlocked fastboot ---
    echo ""
    echo -e "${BOLD}=== STEP 2: Injecting Kaeru/Tanuki Fastboot Exploit ===${NC}"
    local tanuki_pl=""
    local tanuki_lk=""
    for tp in "$TANUKI_DIR/preloader.img" "$TANUKI_DIR/bin/preloader.img" "$TANUKI_DIR/boot0.bin"; do
        [[ -f "$tp" ]] && tanuki_pl="$tp" && break
    done
    for tl in "$TANUKI_DIR/lk.img" "$TANUKI_DIR/bin/lk.img" "$TANUKI_DIR/kaeru.img"; do
        [[ -f "$tl" ]] && tanuki_lk="$tl" && break
    done

    if [[ -z "$tanuki_pl" || -z "$tanuki_lk" ]]; then
        log_err "Tanuki/Kaeru payload files not found in $TANUKI_DIR."
        exit 1
    fi

    wait_for_brom "Step 2: Write Tanuki Preloader" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot0 "$tanuki_pl" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot1 "$tanuki_pl" || exit 1

    wait_for_brom "Step 2: Write Kaeru LK" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write lk_a "$tanuki_lk" || exit 1

    # Write boot-bootloader.bin to misc if present so device reboots straight to fastboot
    if [[ -f "$TANUKI_DIR/boot-bootloader.bin" ]]; then
        "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write misc "$TANUKI_DIR/boot-bootloader.bin" 2>/dev/null || true
    fi

    log_info "Rebooting device into Kaeru Fastboot mode..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" reboot 2>/dev/null || true

    # --- STEP 2B: Flash all 16 OS partitions via fastboot ---
    flash_16_os_via_fastboot "$os_source_dir" || exit 1

    # --- STEP 3: Power-off step before restoring clean preloader & lk via antumbra ---
    echo ""
    echo -e "${BOLD}=== STEP 3: Power Off & Restore Clean Preloader + LK ===${NC}"
    echo "All 16 OS partitions are flashed. Now we must restore clean boot0, boot1, lk_a, and lk_b."
    echo "1. Unplug the USB cable."
    echo "2. Hold POWER (or Volume Down + Power) until the phone completely powers off."
    echo "3. Wait 5 full seconds."
    echo ""

    local tmp_b0="temp_step3_boot0.bin"
    local tmp_b1="temp_step3_boot1.bin"
    trim_gfh_if_needed "$boot0_src" "$tmp_b0"
    trim_gfh_if_needed "$boot1_src" "$tmp_b1"

    wait_for_brom "Step 3: Restore Clean boot0" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot0 "$tmp_b0" || {
        "$ANTUMBRA_NEW" --da "$DA_LAMU" write boot0 "$tmp_b0" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    }
    log_ok "Clean boot0 written."

    wait_for_brom "Step 3: Restore Clean boot1" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write boot1 "$tmp_b1" || {
        "$ANTUMBRA_NEW" --da "$DA_LAMU" write boot1 "$tmp_b1" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    }
    log_ok "Clean boot1 written."

    wait_for_brom "Step 3: Restore Clean lk_a" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write lk_a "$lka_src" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    log_ok "Clean lk_a written."

    wait_for_brom "Step 3: Restore Clean lk_b" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" write lk_b "$lkb_src" || { rm -f "$tmp_b0" "$tmp_b1"; exit 1; }
    log_ok "Clean lk_b written."

    rm -f "$tmp_b0" "$tmp_b1"

    # --- STEP 4: Bootloader Lock Policy (Unlocked by default unless approved) ---
    echo ""
    echo -e "${BOLD}=== STEP 4: Bootloader Lock Policy ===${NC}"
    echo "By default, the bootloader stays UNLOCKED so you can boot and verify the system."
    local lock_now
    lock_now=$(read_choice "Do you want to lock the bootloader now? [YES/NO]: " "^(YES|NO)$")
    if [[ "$lock_now" == "YES" ]]; then
        run_only_lock_back_phone
    else
        log_info "Keeping bootloader UNLOCKED. Rebooting device..."
        "$ANTUMBRA_NEW" --da "$DA_PRIMARY" reboot 2>/dev/null || true
    fi

    echo ""
    log_ok "=================================================================="
    log_ok "ALL 18 PARTITIONS COMPLETED SUCCESSFULLY ($mode)!"
    log_ok "=================================================================="
}

# ==============================================================================
# Step 0: Startup Menu & Device Inspection
# ==============================================================================
main() {
    clear 2>/dev/null || true
    echo -e "${BOLD}==================================================================${NC}"
    echo -e "${BOLD}   Moto G05 (lamu / XT2523-2) One-Pass Safe Flash Script ($SCRIPT_VER)  ${NC}"
    echo -e "${BOLD}==================================================================${NC}"
    echo ""

    check_prerequisites

    echo ""
    echo -e "${BOLD}=== Startup Menu ===${NC}"
    echo "  [1] Normal inspection, backup, restore, or flash workflow"
    echo "  [2] Only lock back phone (already flashed & tested)"
    echo "  [3] Cancel and exit"
    echo ""
    local start_opt
    start_opt=$(read_choice "Select option [1/2/3]: " "^[123]$")

    case "$start_opt" in
        2)
            run_only_lock_back_phone
            exit 0
            ;;
        3)
            log_info "Cancelled by user."
            exit 0
            ;;
    esac

    # Step 0 Inspection
    echo ""
    echo -e "${BOLD}=== STEP 0: Device Inspection & Atomic Boot Backup ===${NC}"
    wait_for_brom "Step 0: Inspect Current Partitions" || exit 1

    mkdir -p "temp_inspect"
    log_info "Reading current boot0, boot1, lk_a, lk_b, seccfg..."
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read boot0 "temp_inspect/boot0.bin" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read boot1 "temp_inspect/boot1.bin" || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read lk_a  "temp_inspect/lk_a.bin"  || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read lk_b  "temp_inspect/lk_b.bin"  || exit 1
    "$ANTUMBRA_NEW" --da "$DA_PRIMARY" read seccfg "temp_inspect/seccfg.bin" 2>/dev/null || true

    local tanuki_detected=0
    for chk in "temp_inspect/boot0.bin" "temp_inspect/boot1.bin" "temp_inspect/lk_a.bin" "temp_inspect/lk_b.bin"; do
        if is_tanuki_signature_present "$chk"; then
            tanuki_detected=1
            log_warn "Tanuki/Kaeru signature detected in $chk!"
        fi
    done

    if (( tanuki_detected == 1 )); then
        # ======================================================================
        # CASE 1: Tanuki/Kaeru Found on Phone (Do NOT overwrite clean backups!)
        # ======================================================================
        rm -rf "temp_inspect"
        echo ""
        echo -e "${YELLOW}${BOLD}==================================================================${NC}"
        echo -e "${YELLOW}${BOLD}   CASE 1: TANUKI / KAERU PRELOAD DETECTED ON PHONE               ${NC}"
        echo -e "${YELLOW}${BOLD}==================================================================${NC}"
        echo "Existing backup folder ($BACKUP_BOOT_DIR) will NOT be overwritten."
        echo ""
        echo "Choose an action:"
        echo "  [1] Restore ONLY the 4 backed-up preload/boot files (boot0, boot1, lk_a, lk_b)"
        echo "  [2] Flash ALL 18 new stock firmware files"
        echo "  [3] Cancel and exit"
        echo "  [4] Restore COMPLETE 18-partition backup (4 boot files + 16 OS images)"
        echo ""
        local c1_choice
        c1_choice=$(read_choice "Select option [1/2/3/4]: " "^[1234]$")

        case "$c1_choice" in
            1)
                restore_only_4_boot_files
                ;;
            2)
                run_onepass_18_partition_pipeline "NEW_FIRMWARE"
                ;;
            3)
                log_info "Cancelled by user. No changes made."
                exit 0
                ;;
            4)
                run_onepass_18_partition_pipeline "FULL_BACKUP"
                ;;
        esac
    else
        # ======================================================================
        # CASE 2: Clean Phone (No Tanuki Found)
        # ======================================================================
        echo ""
        echo -e "${GREEN}${BOLD}==================================================================${NC}"
        echo -e "${GREEN}${BOLD}   CASE 2: CLEAN STOCK PRELOADER DETECTED ON PHONE                ${NC}"
        echo -e "${GREEN}${BOLD}==================================================================${NC}"

        if [[ -d "$BACKUP_BOOT_DIR" && -f "$BACKUP_BOOT_DIR/boot0.bin" ]]; then
            log_info "Clean boot backup already exists in $BACKUP_BOOT_DIR (preserving original)."
            rm -rf "temp_inspect"
        else
            mkdir -p "$BACKUP_BOOT_DIR"
            mv temp_inspect/* "$BACKUP_BOOT_DIR/"
            rm -rf "temp_inspect"
            (cd "$BACKUP_BOOT_DIR" && sha256sum *.bin > sha256sums.txt)
            log_ok "Saved verified clean 5-file boot backup into $BACKUP_BOOT_DIR"
        fi

        # v40 NEW: Offer full 18-partition backup creation with storage check
        backup_full_16_os_partitions || log_warn "Full 16-OS backup did not complete."

        # v40 NEW: 4-option menu when Tanuki is NOT found
        echo ""
        echo -e "${BOLD}=== Clean Phone Action Menu ===${NC}"
        echo "  [1] Restore COMPLETE 18-partition backup (4 boot files + 16 OS images)"
        echo "  [2] Flash ALL 18 new stock firmware files"
        echo "  [3] Lock back already flashed and tested phone"
        echo "  [4] Cancel and exit"
        echo ""
        local c2_choice
        c2_choice=$(read_choice "Select option [1/2/3/4]: " "^[1234]$")

        case "$c2_choice" in
            1)
                run_onepass_18_partition_pipeline "FULL_BACKUP"
                ;;
            2)
                run_onepass_18_partition_pipeline "NEW_FIRMWARE"
                ;;
            3)
                run_only_lock_back_phone
                ;;
            4)
                log_info "Cancelled by user. No changes made."
                exit 0
                ;;
        esac
    fi
}

main "$@"
