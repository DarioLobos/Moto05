#!/usr/bin/env bash
# ==============================================================================
# moto_g05_onepass_flash_v39.sh
# Feature Release: Adds Option in Step 0 ("Only lock back phone — This option is
# for already flashed phones and tested") That Guides Manual Fastboot Entry
# (Turn off phone, wait 5 seconds, press Vol+ and Power to enter fastboot,
# confirm OK or Ctrl+C to abort), Checks via `fastboot` Whether the Bootloader
# Is Unlocked, and Locks It Back Only If Unlocked; Preserves All v38 Fixes
#
# ==============================================================================
# WHAT v39 UPDATES (FROM v38)
# ==============================================================================
# 1. Pre-Step 0 / Step 0 Startup Mode Menu:
#      - Before connecting in BROM/Download Agent mode, Step 0 offers:
#          * [1] Continue normal inspection & flashing workflow
#          * [2] Only lock back phone (This option is for already flashed phones and tested)
#      - When [2] is selected:
#          * Displays clear instructions:
#              "Turn off the phone, wait 5 seconds, press Vol+ and Power and
#               enter to fastboot, then press OK (or Ctrl+C to abort)."
#          * Verifies `fastboot devices` connection.
#          * Checks `fastboot getvar unlocked` / `fastboot oem device-info` to
#            verify whether the bootloader is currently unlocked.
#          * If already locked, reports cleanly and exits without changes.
#          * If unlocked, prompts for final confirmation and runs
#            `fastboot flashing lock` (with `fastboot oem lock` fallback).
# 2. Preserves All v38 Flashing & Safety Fixes:
#      - Flashes all 16 OS partitions (`boot.img`, `super.img`, etc.) in Step 3
#        while unlocked `kaeru` fastboot is active.
#      - Explicit power-off prompt in Step 4 before restoring clean stock
#        `preloader`, `preloader_backup`, `lk_a`, and `lk_b` via `antumbra`
#        (`DA_BR.bin`).
#      - Leaves bootloader unlocked by default unless explicitly approved.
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

trap 'echo ""; log_warn "Interrupted by user (Ctrl+C). Exiting safely."; exit 130' INT TERM

# ------------------------------------------------------------------------------
# STRICT REGEX-FILTERED INPUT HELPER (SILENTLY IGNORES INVALID KEYS)
# ------------------------------------------------------------------------------
prompt_choice() {
    local __var_name="$1"
    local __prompt="$2"
    local __exact_re="$3"
    local __prefix_re="$4"
    local __auto_submit="${5:-0}"

    local __buf=""
    local __ch=""
    local __low=""
    local __cand=""

    printf "%s" "$__prompt"

    while true; do
        IFS= read -rsn1 __ch || true

        if [[ -z "$__ch" ]]; then
            if [[ -n "$__buf" && "$__buf" =~ ^(${__exact_re})$ ]]; then
                printf "\n"
                printf -v "$__var_name" '%s' "$__buf"
                return 0
            fi
            continue
        fi

        if [[ "$__ch" == $'\x7f' || "$__ch" == $'\x08' ]]; then
            if [[ -n "$__buf" ]]; then
                __buf="${__buf%?}"
                printf "\b \b"
            fi
            continue
        fi

        if [[ "$__ch" == $'\x1b' ]]; then
            read -rsn2 -t 0.01 _ || true
            continue
        fi

        __low="${__ch,,}"
        __cand="${__buf}${__low}"

        if [[ "$__cand" =~ ^(${__prefix_re})$ ]]; then
            __buf="$__cand"
            printf "%s" "$__ch"
            if [[ "$__auto_submit" -eq 1 && "$__buf" =~ ^(${__exact_re})$ ]]; then
                printf "\n"
                printf -v "$__var_name" '%s' "$__buf"
                return 0
            fi
        fi
    done
}

# ------------------------------------------------------------------------------
# 1. LOCATE TANUKI DIRECTORY, DUAL ANTUMBRA BINARIES & DOWNLOAD AGENTS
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

# Primary DA for antumbra (patched SLA/DAA bypass DA_BR.bin)
DA_FILE=""
for da_cand in "$TANUKI_DIR/bin/DA_BR.bin" "$TANUKI_DIR/DA_BR.bin" "$SCRIPT_DIR/DA_BR.bin"; do
    if [[ -f "$da_cand" ]]; then
        DA_FILE="$da_cand"
        break
    fi
done
if [[ -z "$DA_FILE" ]]; then
    log_err "Missing required Download Agent (DA_BR.bin) in $TANUKI_DIR/bin or $SCRIPT_DIR"
    exit 1
fi

# Optional OEM DA fallback (note: requires SLA/DAA auth on locked BROM)
DA_FALLBACK=""
for oem_cand in "$SCRIPT_DIR/DA_A15_lamu_v1.bin" "$SCRIPT_DIR/MTK_AllInOne_DA.bin" "$TANUKI_DIR/bin/DA_A15_lamu_v1.bin"; do
    if [[ -f "$oem_cand" ]]; then
        DA_FALLBACK="$oem_cand"
        break
    fi
done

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

for req_tanuki in "$TANUKI_PRELOADER" "$TANUKI_KAERU"; do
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
FASTBOOT_CMD=("$FASTBOOT_BIN")

# Run `fastboot devices` and verify whether the computer recognizes the phone; abort if not
verify_fastboot_connected() {
    local stage_label="$1"
    local max_wait_sec=15
    local elapsed=0
    local fb_out=""

    log_info "Checking 'fastboot devices' (${stage_label})..."
    while [[ "$elapsed" -lt "$max_wait_sec" ]]; do
        fb_out=$("$FASTBOOT_BIN" devices 2>&1 || true)
        if echo "$fb_out" | grep -qE '^[[:alnum:]_-]+[[:space:]]+fastboot'; then
            FASTBOOT_CMD=("$FASTBOOT_BIN")
            log_ok "Fastboot device recognized (${stage_label}): $(echo "$fb_out" | grep -E '^[[:alnum:]_-]+[[:space:]]+fastboot' | head -n1)"
            return 0
        fi
        if echo "$fb_out" | grep -qi 'no permissions'; then
            fb_out=$(sudo "$FASTBOOT_BIN" devices 2>&1 || true)
            if echo "$fb_out" | grep -qE '^[[:alnum:]_-]+[[:space:]]+fastboot'; then
                FASTBOOT_CMD=(sudo "$FASTBOOT_BIN")
                log_ok "Fastboot device recognized via sudo (${stage_label}): $(echo "$fb_out" | grep -E '^[[:alnum:]_-]+[[:space:]]+fastboot' | head -n1)"
                return 0
            fi
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    echo ""
    echo -e "${YELLOW}${BOLD}>>> ACTION REQUIRED: Reconnect Moto G05 for Fastboot (${stage_label})${NC}"
    echo "    Ensure the phone is in fastboot mode and connected via USB-C cable."
    local _fb_ready=""
    prompt_choice _fb_ready "    Type 'OK' + Enter after connecting (or Ctrl+C to abort): " "ok" "o|ok" 0

    log_info "Re-checking 'fastboot devices' (${stage_label})..."
    local retry=0
    while [[ "$retry" -lt 10 ]]; do
        fb_out=$("$FASTBOOT_BIN" devices 2>&1 || true)
        if echo "$fb_out" | grep -qE '^[[:alnum:]_-]+[[:space:]]+fastboot'; then
            FASTBOOT_CMD=("$FASTBOOT_BIN")
            log_ok "Fastboot device recognized (${stage_label}): $(echo "$fb_out" | grep -E '^[[:alnum:]_-]+[[:space:]]+fastboot' | head -n1)"
            return 0
        fi
        fb_out=$(sudo "$FASTBOOT_BIN" devices 2>&1 || true)
        if echo "$fb_out" | grep -qE '^[[:alnum:]_-]+[[:space:]]+fastboot'; then
            FASTBOOT_CMD=(sudo "$FASTBOOT_BIN")
            log_ok "Fastboot device recognized via sudo (${stage_label}): $(echo "$fb_out" | grep -E '^[[:alnum:]_-]+[[:space:]]+fastboot' | head -n1)"
            return 0
        fi
        sleep 1
        retry=$((retry + 1))
    done

    echo ""
    log_err "Computer does NOT recognize the device in 'fastboot devices' (${stage_label})."
    log_err "Last 'fastboot devices' output: ${fb_out:-<empty>}"
    log_err "Aborting safely."
    exit 1
}

# Dedicated function for "Only lock back phone" mode
run_only_lock_back_phone() {
    echo ""
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${CYAN}${BOLD}  ONLY LOCK BACK PHONE (For Already Flashed & Tested Phones)${NC}"
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${YELLOW}${BOLD}>>> INSTRUCTIONS:${NC}"
    echo "    1. Turn off the phone completely."
    echo "    2. Wait 5 seconds."
    echo "    3. Press Vol+ and Power and enter to fastboot (connect USB-C cable)."
    echo "    4. Then type OK + Enter (or press Ctrl+C to abort)."
    echo ""

    local _ok_confirm=""
    prompt_choice _ok_confirm "Type 'OK' + Enter once the phone is in fastboot (or Ctrl+C to abort): " "ok" "o|ok" 0

    verify_fastboot_connected "only-lock-back check"

    log_info "Checking bootloader lock status via fastboot..."
    local unlocked_out=""
    local devinfo_out=""
    local all_out=""

    unlocked_out=$("${FASTBOOT_CMD[@]}" getvar unlocked 2>&1 || true)
    devinfo_out=$("${FASTBOOT_CMD[@]}" oem device-info 2>&1 || true)

    echo "$unlocked_out"
    if [[ -n "$devinfo_out" ]]; then
        echo "$devinfo_out"
    fi

    if echo "$unlocked_out" | grep -qi 'kaeru'; then
        log_err "Device is still running temporary 'kaeru' bootloader, NOT clean stock lk.img!"
        log_err "Aborting lock to prevent a brick. Run the normal flash/restore workflow first so stock lk.img is restored."
        exit 1
    fi

    local is_unlocked=0
    if echo "$unlocked_out" | grep -qiE 'unlocked:[[:space:]]*yes'; then
        is_unlocked=1
    elif echo "$devinfo_out" | grep -qiE 'Device unlocked:[[:space:]]*true'; then
        is_unlocked=1
    else
        all_out=$("${FASTBOOT_CMD[@]}" getvar all 2>&1 || true)
        if echo "$all_out" | grep -qi 'kaeru'; then
            log_err "Device is still running temporary 'kaeru' bootloader, NOT clean stock lk.img!"
            log_err "Aborting lock to prevent a brick."
            exit 1
        fi
        if echo "$all_out" | grep -qiE 'unlocked:[[:space:]]*yes'; then
            is_unlocked=1
        fi
    fi

    if [[ "$is_unlocked" -ne 1 ]]; then
        echo ""
        log_ok "Bootloader is ALREADY LOCKED (unlocked: no). No action needed."
        exit 0
    fi

    echo ""
    log_warn "Bootloader status confirmed: UNLOCKED (unlocked: yes)."
    log_warn "Locking the bootloader will wipe userdata if required by Motorola fastboot and enforce verified boot."
    local _lock_confirm=""
    prompt_choice _lock_confirm "Type 'LOCK' + Enter to lock the bootloader back now (or Ctrl+C to abort): " "lock" "l|lo|loc|lock" 0

    log_info "Sending fastboot lock command..."
    if ! "${FASTBOOT_CMD[@]}" flashing lock; then
        log_warn "'fastboot flashing lock' returned non-zero; trying 'fastboot oem lock'..."
        "${FASTBOOT_CMD[@]}" oem lock || true
    fi

    echo ""
    log_warn "Check the Moto G05 screen now: if prompted to confirm locking, use Volume keys to select 'Lock the bootloader' and press Power."
    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  BOOTLOADER LOCK COMMAND COMPLETED!${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    local _rb_choice=""
    prompt_choice _rb_choice "Do you want to reboot the phone now? [Y/N]: " "[yn]" "[yn]" 1
    if [[ "$_rb_choice" == "y" ]]; then
        "${FASTBOOT_CMD[@]}" reboot || true
    else
        log_info "Staying in fastboot mode. Run 'fastboot reboot' when ready."
    fi
    exit 0
}

# ------------------------------------------------------------------------------
# 2. STARTUP BANNER & STEP 0 MODE SELECTION
# ------------------------------------------------------------------------------
echo -e "${BOLD}======================================================================${NC}"
echo -e "${BOLD}  Moto G05 (lamu / XT2523-2) Atomic-Backup & Protected Flash Tool (v39)${NC}"
echo -e "${BOLD}======================================================================${NC}"
log_info "Flash Dir      : $SCRIPT_DIR"
log_info "New Antumbra   : $ANTUMBRA_NEW"
log_info "Tanuki Antumbra: $ANTUMBRA_TANUKI"
log_info "Primary DA     : $DA_FILE"
if [[ -n "$DA_FALLBACK" ]]; then
    log_info "Fallback DA    : $DA_FALLBACK"
fi
log_info "Fastboot       : $FASTBOOT_BIN"

echo ""
echo -e "${BOLD}--- STEP 0: SELECT OPERATION MODE ---${NC}"
echo "Select an option (other keys are ignored; Ctrl+C aborts):"
echo "  [1] Inspect phone & flash / restore firmware (normal workflow)"
echo "  [2] Only lock back phone (This option is for already flashed phones and tested)"
echo "  [3] Cancel and exit"
STARTUP_MODE=""
prompt_choice STARTUP_MODE "Select [1, 2, or 3]: " "[123]" "[123]" 1

case "$STARTUP_MODE" in
    2)
        run_only_lock_back_phone
        ;;
    3)
        log_info "Cancelled by user (selected 3). No changes made."
        exit 0
        ;;
    1)
        log_ok "Selected [1]: Proceeding with automatic phone inspection & flash workflow."
        ;;
esac

# ------------------------------------------------------------------------------
# 3. VERIFY FIRMWARE DIRECTORY & EXTRACT PACKAGE METADATA
# ------------------------------------------------------------------------------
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
    echo "    1. Unplug the USB-C cable (if connected)."
    echo "    2. Ensure the Moto G05 is completely POWERED OFF (if still in fastboot, hold Power ~10s until screen turns off)."
    echo "    3. Wait 5 seconds, then connect the USB-C cable."
    if [[ -n "$CATCH_BIN" ]]; then
        log_info "Waiting for fresh MediaTek USB connection (0x0e8d)..."
        sudo "$CATCH_BIN" || true
    else
        local _ready=""
        prompt_choice _ready "    Type 'GO' + Enter as you connect the phone (or Ctrl+C to cancel): " "go" "g|go" 0
    fi
}

# Safe fastboot partition flasher that verifies slot/partition acceptance
flash_fastboot_partition() {
    local part="$1"
    local img_path="$2"

    log_info "fastboot flash ${part} $(basename "$img_path")"
    if "${FASTBOOT_CMD[@]}" flash "$part" "$img_path"; then
        return 0
    fi

    log_warn "Direct flash to '${part}' failed; retrying with explicit '${part}_a' and '${part}_b' slots..."
    if "${FASTBOOT_CMD[@]}" flash "${part}_a" "$img_path" && "${FASTBOOT_CMD[@]}" flash "${part}_b" "$img_path"; then
        return 0
    fi

    log_err "Failed to flash ${part} ($(basename "$img_path")) via fastboot!"
    return 1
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

validate_complete_backup_dir() {
    local bdir="$1"
    local min_bytes=65536
    for req_file in "boot0.bin" "boot1.bin" "lk_a.bin" "lk_b.bin"; do
        local fpath="$bdir/$req_file"
        if [[ ! -f "$fpath" ]]; then
            return 1
        fi
        local fsize
        fsize=$(stat -c%s "$fpath" 2>/dev/null || echo 0)
        if [[ "$fsize" -lt "$min_bytes" ]]; then
            return 1
        fi
    done
    if is_tanuki_preloader "$bdir/boot0.bin" || is_tanuki_preloader "$bdir/boot1.bin"; then
        return 1
    fi
    if is_tanuki_lk "$bdir/lk_a.bin" || is_tanuki_lk "$bdir/lk_b.bin"; then
        return 1
    fi
    return 0
}

validate_full_os_backup_dir() {
    local osdir="$1"
    [[ -d "$osdir" ]] || return 1
    for part in "${OS_PARTITIONS[@]}"; do
        if [[ ! -f "$osdir/${part}.img" && ! -f "$osdir/${part}_a.img" ]]; then
            return 1
        fi
    done
    return 0
}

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
        rm -f "$out_file"
        if sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "$candidate" "$out_file" >/dev/null 2>&1; then
            local fsize
            fsize=$(stat -c%s "$out_file" 2>/dev/null || echo 0)
            if [[ "$fsize" -ge 65536 ]]; then
                log_ok "Read boot partition '${candidate}' (${fsize} bytes)."
                return 0
            fi
        fi
    done
    rm -f "$out_file"
    return 1
}

# Extract the exact signed MMM/BRLYT preloader image using MediaTek GFH FILE_INFO
prepare_preloader_payload() {
    local src_file="$1"
    local out_file="$2"

    if command -v python3 >/dev/null 2>&1; then
        local trim_info=""
        if trim_info=$(python3 - "$src_file" "$out_file" <<'PY'
import struct, sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as f:
    data = f.read()

start = 0
if data.startswith(b"EMMC_BOOT"):
    idx = data.find(b"MMM", 0x200, 0x2000)
    if idx != -1:
        start = idx
elif not data.startswith(b"MMM"):
    idx = data.find(b"MMM", 0, 0x4000)
    if idx != -1:
        start = idx

payload = data[start:]
exact_len = None
method = "nonzero-tail"

fi_pos = payload.find(b"FILE_INFO", 0, 0x40)
if fi_pos != -1 and len(payload) >= fi_pos + 0x28:
    file_len, max_size, content_off, sig_len = struct.unpack_from("<IIII", payload, fi_pos + 0x18)
    if 0x10000 <= file_len <= len(payload):
        exact_len = file_len
        method = f"GFH(file_len={file_len},sig_len={sig_len})"

if exact_len is None:
    end = len(payload)
    while end > 0 and payload[end - 1] == 0:
        end -= 1
    exact_len = (end + 15) & ~15
    if exact_len > len(payload):
        exact_len = len(payload)

trimmed = payload[:exact_len]
with open(dst, "wb") as f:
    f.write(trimmed)

print(f"offset={start} size={len(trimmed)} method={method}")
PY
); then
            log_info "Prepared $(basename "$src_file") -> $(basename "$out_file") (${trim_info})."
            return 0
        fi
    fi

    local magic9
    magic9=$(head -c 9 "$src_file" 2>/dev/null || true)
    if [[ "$magic9" == "EMMC_BOOT" ]]; then
        dd if="$src_file" of="$out_file" bs=2048 skip=1 status=none
        log_info "Prepared $(basename "$src_file") (stripped 2048-byte EMMC_BOOT header)."
        return 0
    fi

    cp "$src_file" "$out_file"
}

# Write clean stock preloader using `$ANTUMBRA_NEW` + `$DA_FILE` (`DA_BR.bin`)
write_preloader_slot() {
    local part="$1"
    local in_file="$2"
    local need_reconnect="${3:-1}"
    local staged_pl="$PROBE_DIR/staged_${part}_preloader.bin"
    prepare_preloader_payload "$in_file" "$staged_pl"

    local staged_size
    staged_size=$(stat -c%s "$staged_pl" 2>/dev/null || echo 0)

    # 1. Primary: ANTUMBRA_NEW `download` + DA_FILE (`DA_BR.bin`)
    if [[ "$need_reconnect" -eq 1 ]]; then
        wait_for_brom "Reconnect powered-off Moto G05 to write $(basename "$in_file") -> '${part}'"
    fi
    log_info "Writing $(basename "$in_file") (${staged_size} bytes) -> '${part}' via new antumbra download ($(basename "$DA_FILE"))..."
    if sudo "$ANTUMBRA_NEW" download --da "$DA_FILE" "$part" "$staged_pl"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' via new antumbra download."
        return 0
    fi

    # 2. Secondary: ANTUMBRA_NEW `write-flash` + DA_FILE (`DA_BR.bin`)
    wait_for_brom "Reconnect Moto G05 to retry '${part}' via new antumbra write-flash"
    log_info "Retrying $(basename "$in_file") (${staged_size} bytes) -> '${part}' via new antumbra write-flash..."
    if sudo "$ANTUMBRA_NEW" write-flash --da "$DA_FILE" "$part" "$staged_pl"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' via new antumbra write-flash."
        return 0
    fi

    # 3. Tertiary: ANTUMBRA_NEW `write-flash` with full raw eMMC boot image (`in_file`)
    wait_for_brom "Reconnect Moto G05 to retry '${part}' with full boot image"
    log_info "Retrying full $(basename "$in_file") -> '${part}' via new antumbra write-flash..."
    if sudo "$ANTUMBRA_NEW" write-flash --da "$DA_FILE" "$part" "$in_file"; then
        log_ok "Wrote full $(basename "$in_file") -> '${part}' via new antumbra write-flash."
        return 0
    fi

    # 4. Optional fallback: DA_FALLBACK (`DA_A15_lamu_v1.bin`) if available
    if [[ -n "$DA_FALLBACK" ]]; then
        wait_for_brom "Reconnect Moto G05 to retry '${part}' with fallback DA ($(basename "$DA_FALLBACK"))"
        if sudo "$ANTUMBRA_NEW" download --da "$DA_FALLBACK" "$part" "$staged_pl" || \
           sudo "$ANTUMBRA_NEW" write-flash --da "$DA_FALLBACK" "$part" "$staged_pl"; then
            log_ok "Wrote $(basename "$in_file") -> '${part}' via $(basename "$DA_FALLBACK")."
            return 0
        fi
    fi

    log_err "Failed to write preloader to '${part}'."
    return 1
}

# Write clean stock lk.img / lk_a.bin / lk_b.bin via `x-flash rsc-flash`
write_lk_slot() {
    local part="$1"
    local in_file="$2"

    wait_for_brom "Reconnect powered-off Moto G05 to write $(basename "$in_file") -> '${part}'"
    log_info "Writing $(basename "$in_file") -> '${part}' via new antumbra x-flash rsc-flash..."

    if sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FILE" "$part" "$in_file"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' via new antumbra x-flash rsc-flash."
        return 0
    fi

    wait_for_brom "Reconnect Moto G05 to retry '${part}' via tanuki x-flash rsc-flash"
    if sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash "$part" "$in_file" --da "$DA_FILE"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' via tanuki x-flash rsc-flash."
        return 0
    fi

    if [[ -n "$DA_FALLBACK" ]]; then
        wait_for_brom "Reconnect Moto G05 to retry '${part}' with fallback DA ($(basename "$DA_FALLBACK"))"
        if sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FALLBACK" "$part" "$in_file" || \
           sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash "$part" "$in_file" --da "$DA_FALLBACK"; then
            log_ok "Wrote $(basename "$in_file") -> '${part}' via $(basename "$DA_FALLBACK") rsc-flash."
            return 0
        fi
    fi

    log_err "Failed to write $(basename "$in_file") -> '${part}'."
    return 1
}

# ------------------------------------------------------------------------------
# 4. STEP 0B: AUTOMATIC LIVE PARTITION & BOOT INSPECTION
# ------------------------------------------------------------------------------
BOOT_BACKUP_DIR="$SCRIPT_DIR/backup_original_preloader"
FULL_BACKUP_DIR="$SCRIPT_DIR/backup_full_phone"
PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/moto_g05_probe.XXXXXX")"
trap 'rm -rf "$PROBE_DIR"; echo ""; log_warn "Interrupted by user (Ctrl+C). Exiting safely."; exit 130' INT TERM
trap 'rm -rf "$PROBE_DIR"' EXIT

BACKUP_DIR_EXISTS=0
HAS_VALID_COMPLETE_BACKUP=0
HAS_VALID_FULL_OS_BACKUP=0
if [[ -d "$BOOT_BACKUP_DIR" ]] && [[ -n "$(ls -A "$BOOT_BACKUP_DIR" 2>/dev/null)" ]]; then
    BACKUP_DIR_EXISTS=1
    if validate_complete_backup_dir "$BOOT_BACKUP_DIR"; then
        HAS_VALID_COMPLETE_BACKUP=1
        if validate_full_os_backup_dir "$FULL_BACKUP_DIR"; then
            HAS_VALID_FULL_OS_BACKUP=1
        fi
    fi
fi

IS_OLDER_FIRMWARE=0
PHONE_PATCH_NUM=""
DEVICE_HAS_TANUKI=0
LIVE_BOOT0_CLEAN=0
LIVE_BOOT1_CLEAN=0
LIVE_LKA_CLEAN=0
LIVE_LKB_CLEAN=0
LIVE_MISC_HAS_TANUKI=0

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
echo -e "${BOLD}--- STEP 0B: AUTOMATIC LIVE PHONE INSPECTION (Using $(basename "$DA_FILE")) ---${NC}"
wait_for_brom "Connect powered-off Moto G05 to inspect partition names & boot files"

log_info "Reading device GPT partition table (pgpt)..."
if sudo "$ANTUMBRA_NEW" pgpt --da "$DA_FILE" > "$PROBE_DIR/pgpt.txt" 2>&1; then
    log_ok "Device partition table retrieved."
    grep -iE 'preloader|boot0|boot1|lk_|seccfg|misc|kaeru' "$PROBE_DIR/pgpt.txt" || true
    if grep -qi 'kaeru' "$PROBE_DIR/pgpt.txt"; then
        DEVICE_HAS_TANUKI=1
    fi
fi

log_info "Reading live GPT partitions (lk_a, lk_b, seccfg)..."
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "lk_a"   "$PROBE_DIR/live_lk_a.bin"
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "lk_b"   "$PROBE_DIR/live_lk_b.bin"
sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "seccfg" "$PROBE_DIR/live_seccfg.bin"

LIVE_BOOT0_READ=0
if try_read_boot_region "$PROBE_DIR/live_boot0.bin" "preloader" "boot0" "preloader_a" "EMMC_BOOT_1" "1" && \
   try_read_boot_region "$PROBE_DIR/live_boot1.bin" "preloader_backup" "boot1" "preloader_b" "EMMC_BOOT_2" "2"; then
    LIVE_BOOT0_READ=1
fi

if [[ "$LIVE_BOOT0_READ" -eq 1 ]]; then
    if is_tanuki_preloader "$PROBE_DIR/live_boot0.bin"; then
        DEVICE_HAS_TANUKI=1
    else
        LIVE_BOOT0_CLEAN=1
    fi
    if is_tanuki_preloader "$PROBE_DIR/live_boot1.bin"; then
        DEVICE_HAS_TANUKI=1
    else
        LIVE_BOOT1_CLEAN=1
    fi
fi

if is_tanuki_lk "$PROBE_DIR/live_lk_a.bin"; then
    DEVICE_HAS_TANUKI=1
else
    LIVE_LKA_CLEAN=1
fi

if is_tanuki_lk "$PROBE_DIR/live_lk_b.bin"; then
    DEVICE_HAS_TANUKI=1
else
    LIVE_LKB_CLEAN=1
fi

if [[ -f "$TANUKI_BOOT_BL" ]] && sudo "$ANTUMBRA_NEW" upload --da "$DA_FILE" "misc" "$PROBE_DIR/live_misc.bin" >/dev/null 2>&1; then
    if prefix_matches_file "$PROBE_DIR/live_misc.bin" "$TANUKI_BOOT_BL"; then
        DEVICE_HAS_TANUKI=1
        LIVE_MISC_HAS_TANUKI=1
    fi
fi

if [[ -z "$PHONE_PATCH_NUM" ]]; then
    if [[ "$DEVICE_HAS_TANUKI" -eq 1 && "$HAS_VALID_COMPLETE_BACKUP" -eq 1 ]]; then
        PHONE_PATCH_NUM=$(strings "$BOOT_BACKUP_DIR/lk_a.bin" "$BOOT_BACKUP_DIR/boot0.bin" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
    else
        PHONE_PATCH_NUM=$(strings "$PROBE_DIR/live_lk_a.bin" "$PROBE_DIR/live_boot0.bin" 2>/dev/null | grep -oE '20[2-3][0-9]-[0-1][0-9]-[0-3][0-9]' | tr -d '-' | sort -rn | head -n1 || true)
    fi
fi
if [[ -n "$PHONE_PATCH_NUM" && -n "$FW_PATCH_NUM" && "$FW_PATCH_NUM" -lt "$PHONE_PATCH_NUM" ]]; then
    IS_OLDER_FIRMWARE=1
fi

# ------------------------------------------------------------------------------
# 5. AUTOMATIC DECISION TREE WITH STRICT REGEX-FILTERED PROMPTS
# ------------------------------------------------------------------------------
ACTION_MODE=""
RESTORE_PL0_SOURCE=""
RESTORE_PL1_SOURCE=""
RESTORE_LKA_SOURCE=""
RESTORE_LKB_SOURCE=""
OS_SOURCE_DIR="$SCRIPT_DIR"

if [[ "$DEVICE_HAS_TANUKI" -eq 1 ]]; then
    # ==========================================================================
    # CASE 1: TANUKI PRELOADER / PAYLOAD DETECTED ON PHONE
    # ==========================================================================
    echo ""
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    echo -e "${YELLOW}${BOLD}  ALERT: TANUKI PRELOADER / PAYLOAD DETECTED ON PHONE!${NC}"
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    log_warn "Backup creation is DISABLED so tanuki files are NEVER saved."
    log_info "Live slot status -> boot0_clean=$LIVE_BOOT0_CLEAN | boot1_clean=$LIVE_BOOT1_CLEAN | lk_a_clean=$LIVE_LKA_CLEAN | lk_b_clean=$LIVE_LKB_CLEAN | misc_tanuki=$LIVE_MISC_HAS_TANUKI"

    if [[ "$HAS_VALID_COMPLETE_BACKUP" -eq 1 ]]; then
        log_ok "Complete verified boot backup found in $BOOT_BACKUP_DIR (boot0.bin, boot1.bin, lk_a.bin, lk_b.bin)."
        echo ""
        echo "Select what you want to do (other keys are ignored; Ctrl+C cancels):"
        echo "  [1] Restore backed-up boot/lk files ONLY (writes any remaining tanuki slots & clears misc) — leave 16 OS files untouched"
        echo "  [2] Flash ALL 18 new stock firmware files (16 OS files via kaeru fastboot, then stock preloader + lk.img via antumbra) — NO backup made"
        echo "  [3] Cancel and exit without making any changes"
        if [[ "$HAS_VALID_FULL_OS_BACKUP" -eq 1 ]]; then
            echo "  [4] Restore FULL 18-partition backup (16 OS images from backup_full_phone/, then backed-up boot0/boot1/lk_a/lk_b)"
            CASE1_CHOICE=""
            prompt_choice CASE1_CHOICE "Select [1, 2, 3, or 4]: " "[1234]" "[1234]" 1
        else
            CASE1_CHOICE=""
            prompt_choice CASE1_CHOICE "Select [1, 2, or 3]: " "[123]" "[123]" 1
        fi

        case "$CASE1_CHOICE" in
            1)
                ACTION_MODE="RESTORE_BACKUP_ONLY"
                log_ok "Selected [1]: Completing backup restore & clearing tanuki flags."
                ;;
            2)
                if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
                    log_warn "ALERT: Firmware to flash ($FW_PATCH_NUM) is OLDER than phone's original build ($PHONE_PATCH_NUM)."
                    log_warn "Bootloader relocking will be disabled automatically."
                fi
                ACTION_MODE="FLASH_ALL_NEW"
                RESTORE_PL0_SOURCE="$FW_PRELOADER"
                RESTORE_PL1_SOURCE="$FW_PRELOADER"
                RESTORE_LKA_SOURCE="$SCRIPT_DIR/lk.img"
                RESTORE_LKB_SOURCE="$SCRIPT_DIR/lk.img"
                OS_SOURCE_DIR="$SCRIPT_DIR"
                log_ok "Selected [2]: Flashing ALL 18 new stock firmware files (backup untouched)."
                ;;
            3)
                log_info "Cancelled by user (selected 3). No changes made."
                exit 0
                ;;
            4)
                ACTION_MODE="RESTORE_FULL_BACKUP"
                RESTORE_PL0_SOURCE="$BOOT_BACKUP_DIR/boot0.bin"
                RESTORE_PL1_SOURCE="$BOOT_BACKUP_DIR/boot1.bin"
                RESTORE_LKA_SOURCE="$BOOT_BACKUP_DIR/lk_a.bin"
                RESTORE_LKB_SOURCE="$BOOT_BACKUP_DIR/lk_b.bin"
                OS_SOURCE_DIR="$FULL_BACKUP_DIR"
                log_ok "Selected [4]: Restoring FULL 18-partition backup from $BOOT_BACKUP_DIR and $FULL_BACKUP_DIR."
                ;;
        esac
    else
        echo ""
        echo -e "${RED}${BOLD}======================================================================${NC}"
        echo -e "${RED}${BOLD}  BACKUP CORRUPT — ONLY COMPLETE NEW FLASHING IS POSSIBLE.${NC}"
        echo -e "${RED}${BOLD}======================================================================${NC}"
        if [[ "$BACKUP_DIR_EXISTS" -eq 1 ]]; then
            log_err "Incomplete or corrupted backup in $BOOT_BACKUP_DIR (requires valid boot0.bin, boot1.bin, lk_a.bin, AND lk_b.bin)."
            log_err "Refusing to flash boot0/boot1 without matching lk_a/lk_b to prevent a bootloader mismatch brick!"
        else
            log_err "No valid complete backup (boot0.bin, boot1.bin, lk_a.bin, lk_b.bin) found in $BOOT_BACKUP_DIR."
        fi
        echo ""
        echo "Select how to proceed (other keys are ignored; Ctrl+C cancels):"
        echo "  [2] Complete new firmware flash (ALL 18 stock firmware files: 16 OS files via kaeru fastboot, then stock preloader + lk.img)"
        echo "  [3] Cancel and exit without making any changes"
        CORRUPT_CHOICE=""
        prompt_choice CORRUPT_CHOICE "Select [2 or 3]: " "[23]" "[23]" 1

        case "$CORRUPT_CHOICE" in
            2)
                if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
                    log_warn "ALERT: Firmware to flash ($FW_PATCH_NUM) is OLDER than phone's original build ($PHONE_PATCH_NUM)."
                    log_warn "Bootloader relocking will be disabled automatically."
                fi
                ACTION_MODE="FLASH_ALL_NEW"
                RESTORE_PL0_SOURCE="$FW_PRELOADER"
                RESTORE_PL1_SOURCE="$FW_PRELOADER"
                RESTORE_LKA_SOURCE="$SCRIPT_DIR/lk.img"
                RESTORE_LKB_SOURCE="$SCRIPT_DIR/lk.img"
                OS_SOURCE_DIR="$SCRIPT_DIR"
                log_ok "Selected [2]: Proceeding with complete new firmware flash."
                ;;
            3)
                log_info "Cancelled by user (selected 3). No changes made."
                exit 0
                ;;
        esac
    fi

else
    # ==========================================================================
    # CASE 2: NO TANUKI DETECTED (CLEAN PHONE STATE -> ATOMIC 4-FILE BACKUP)
    # ==========================================================================
    echo ""
    echo -e "${CYAN}${BOLD}======================================================================${NC}"
    echo -e "${CYAN}${BOLD}  CLEAN (NON-TANUKI) BOOT DETECTED ON PHONE${NC}"
    echo -e "${CYAN}${BOLD}======================================================================${NC}"

    if [[ "$LIVE_BOOT0_READ" -ne 1 ]]; then
        log_err "Cannot read hardware boot0/boot1 (preloader / preloader_backup) from device."
        log_err "Aborting backup because a valid backup requires boot0, boot1, lk_a, AND lk_b together!"
        exit 1
    fi

    if is_tanuki_preloader "$PROBE_DIR/live_boot0.bin" || is_tanuki_preloader "$PROBE_DIR/live_boot1.bin" || \
       is_tanuki_lk "$PROBE_DIR/live_lk_a.bin" || is_tanuki_lk "$PROBE_DIR/live_lk_b.bin"; then
        log_err "Tanuki signature detected during backup verification — aborting backup save!"
        exit 1
    fi

    mkdir -p "$BOOT_BACKUP_DIR"

    if [[ "$BACKUP_DIR_EXISTS" -eq 1 ]]; then
        if [[ "$HAS_VALID_COMPLETE_BACKUP" -ne 1 ]] || ! cmp -s "$PROBE_DIR/live_lk_a.bin" "$BOOT_BACKUP_DIR/lk_a.bin"; then
            ARCHIVE_DIR="${BOOT_BACKUP_DIR}_$(date +%Y%m%d_%H%M%S)"
            mv "$BOOT_BACKUP_DIR" "$ARCHIVE_DIR"
            mkdir -p "$BOOT_BACKUP_DIR"
            log_info "Archived previous backup folder to $ARCHIVE_DIR"
        fi
    fi

    cp "$PROBE_DIR/live_boot0.bin"  "$BOOT_BACKUP_DIR/boot0.bin"
    cp "$PROBE_DIR/live_boot1.bin"  "$BOOT_BACKUP_DIR/boot1.bin"
    cp "$PROBE_DIR/live_lk_a.bin"   "$BOOT_BACKUP_DIR/lk_a.bin"
    cp "$PROBE_DIR/live_lk_b.bin"   "$BOOT_BACKUP_DIR/lk_b.bin"
    cp "$PROBE_DIR/live_seccfg.bin" "$BOOT_BACKUP_DIR/seccfg.bin"
    (cd "$BOOT_BACKUP_DIR" && sha256sum boot0.bin boot1.bin lk_a.bin lk_b.bin seccfg.bin > sha256sums.txt)

    if ! validate_complete_backup_dir "$BOOT_BACKUP_DIR"; then
        log_err "Backup verification failed after copying — one or more of boot0, boot1, lk_a, lk_b is invalid!"
        exit 1
    fi
    log_ok "Saved & verified complete atomic backup (boot0, boot1, lk_a, lk_b, seccfg) in $BOOT_BACKUP_DIR"

    BOOT_DIFFERS=0
    if ! prefix_matches_file "$PROBE_DIR/live_boot0.bin" "$FW_PRELOADER"; then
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
        log_ok "Your current clean partitions (boot0, boot1, lk_a, lk_b, seccfg) have been safely backed up."
    else
        log_ok "Phone's present boot matches the new firmware package."
    fi

    echo ""
    echo -e "${BOLD}Do you want to continue flashing all the new partitions or cancel the operation?${NC}"
    CONFIRM_FLASH=""
    prompt_choice CONFIRM_FLASH "Type 'YES' or 'CANCEL' + Enter (other keys are ignored; Ctrl+C cancels): " "yes|cancel" "y|ye|yes|c|ca|can|canc|cance|cancel" 0
    if [[ "$CONFIRM_FLASH" == "cancel" ]]; then
        log_info "Cancelled safely before tanuki altered preloader. No changes were made."
        exit 0
    fi

    ACTION_MODE="FLASH_ALL_NEW"
    RESTORE_PL0_SOURCE="$FW_PRELOADER"
    RESTORE_PL1_SOURCE="$FW_PRELOADER"
    RESTORE_LKA_SOURCE="$SCRIPT_DIR/lk.img"
    RESTORE_LKB_SOURCE="$SCRIPT_DIR/lk.img"
    OS_SOURCE_DIR="$SCRIPT_DIR"
fi

# ------------------------------------------------------------------------------
# 6. EXECUTE RESTORE-ONLY OR FULL 18-PARTITION FLASH
# ------------------------------------------------------------------------------
if [[ "$ACTION_MODE" == "RESTORE_BACKUP_ONLY" ]]; then
    if ! validate_complete_backup_dir "$BOOT_BACKUP_DIR"; then
        log_err "Backup corrupt — only complete new flashing is possible."
        exit 1
    fi

    echo ""
    echo -e "${BOLD}--- RESTORING BACKED-UP BOOT & LK FILES ---${NC}"

    if [[ "$LIVE_BOOT0_CLEAN" -eq 1 ]]; then
        log_ok "Slot 'preloader' (boot0) already matches clean stock — skipping redundant write."
    else
        write_preloader_slot "preloader" "$BOOT_BACKUP_DIR/boot0.bin" 1
    fi

    if [[ "$LIVE_BOOT1_CLEAN" -eq 1 ]]; then
        log_ok "Slot 'preloader_backup' (boot1) already matches clean stock — skipping redundant write."
    else
        write_preloader_slot "preloader_backup" "$BOOT_BACKUP_DIR/boot1.bin" 1
    fi

    if [[ "$LIVE_LKA_CLEAN" -eq 1 ]]; then
        log_ok "Slot 'lk_a' already matches clean stock — skipping redundant write."
    else
        write_lk_slot "lk_a" "$BOOT_BACKUP_DIR/lk_a.bin"
    fi

    if [[ "$LIVE_LKB_CLEAN" -eq 1 ]]; then
        log_ok "Slot 'lk_b' already matches clean stock — skipping redundant write."
    else
        write_lk_slot "lk_b" "$BOOT_BACKUP_DIR/lk_b.bin"
    fi

    if [[ "$LIVE_MISC_HAS_TANUKI" -eq 1 ]]; then
        wait_for_brom "Reconnect Moto G05 one final time to clear 'misc' and reboot into Android"
        log_info "Clearing tanuki boot message from misc..."
        sudo "$ANTUMBRA_NEW" erase --da "$DA_FILE" "misc" >/dev/null 2>&1 || true
        log_info "Rebooting device..."
        sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true
    else
        log_info "Unplug USB-C cable and press Power to boot into Android."
    fi

    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  ALL 4 BACKED-UP BOOT & LK FILES RESTORED! (16 OS FILES UNTOUCHED)${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    exit 0
fi

# --- STEP 2: TEMPORARY TANUKI EXPLOIT & UNLOCK ---
echo ""
echo -e "${BOLD}--- STEP 2: Injecting Temporary Kaeru Bootloader & Unlocking ---${NC}"

wait_for_brom "Reconnect Moto G05 for Step 2 (1/5): Write tanuki preloader -> 'preloader'"
log_info "Step 2 (1/5): Writing preloader_raw.img -> 'preloader'..."
sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" preloader "$TANUKI_PRELOADER"

wait_for_brom "Reconnect Moto G05 for Step 2 (2/5): Write tanuki preloader -> 'preloader_backup'"
log_info "Step 2 (2/5): Writing preloader_raw.img -> 'preloader_backup'..."
sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" preloader_backup "$TANUKI_PRELOADER"

wait_for_brom "Reconnect Moto G05 for Step 2 (3/5): Write lamu-kaeru.bin -> 'lk_a'"
log_info "Step 2 (3/5): Writing lamu-kaeru.bin -> 'lk_a'..."
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash lk_a "$TANUKI_KAERU" --da "$DA_FILE"

wait_for_brom "Reconnect Moto G05 for Step 2 (4/5): Write lamu-kaeru.bin -> 'lk_b'"
log_info "Step 2 (4/5): Writing lamu-kaeru.bin -> 'lk_b'..."
sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash lk_b "$TANUKI_KAERU" --da "$DA_FILE"

if [[ -f "$TANUKI_BOOT_BL" ]]; then
    wait_for_brom "Reconnect Moto G05 for Step 2 (5/5): Write boot-bootloader.bin -> 'misc'"
    log_info "Step 2 (5/5): Writing boot-bootloader.bin -> 'misc'..."
    sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash misc "$TANUKI_BOOT_BL" --da "$DA_FILE" || true
fi

wait_for_brom "Reconnect Moto G05 to reboot into kaeru fastboot"
log_info "Rebooting into kaeru fastboot..."
sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true

verify_fastboot_connected "kaeru fastboot stage"

"${FASTBOOT_CMD[@]}" oem kaeru-version || true
"${FASTBOOT_CMD[@]}" erase misc || true
if ! "${FASTBOOT_CMD[@]}" oem seccfg-unlock; then
    log_warn "'oem seccfg-unlock' returned non-zero; falling back to 'flashing unlock'..."
    "${FASTBOOT_CMD[@]}" flashing unlock || true
    log_warn "If prompted on the phone screen, press Volume Up to confirm unlock."
fi
sleep 2

# --- STEP 3: FLASH ALL 16 OS PARTITIONS WHILE KAERU FASTBOOT IS ACTIVE ---
echo ""
echo -e "${BOLD}--- STEP 3: Flashing All 16 OS Partitions via Kaeru Fastboot ---${NC}"
log_info "Keeping kaeru bootloader active during OS flash so stock GPS auth does not block flashing..."

for part in "${OS_PARTITIONS[@]}"; do
    if [[ -f "$OS_SOURCE_DIR/${part}.img" ]]; then
        flash_fastboot_partition "$part" "$OS_SOURCE_DIR/${part}.img"
    elif [[ -f "$OS_SOURCE_DIR/${part}_a.img" ]]; then
        log_info "fastboot flash ${part}_a ${part}_a.img"
        "${FASTBOOT_CMD[@]}" flash "${part}_a" "$OS_SOURCE_DIR/${part}_a.img"
        if [[ -f "$OS_SOURCE_DIR/${part}_b.img" ]]; then
            log_info "fastboot flash ${part}_b ${part}_b.img"
            "${FASTBOOT_CMD[@]}" flash "${part}_b" "$OS_SOURCE_DIR/${part}_b.img"
        fi
    else
        log_err "Missing OS image for partition '${part}' in $OS_SOURCE_DIR"
        exit 1
    fi
done

echo ""
WIPE_CHOICE=""
prompt_choice WIPE_CHOICE "Do you want to wipe userdata (recommended when switching firmware builds)? [Y/N]: " "[yn]" "[yn]" 1
if [[ "$WIPE_CHOICE" == "y" ]]; then
    "${FASTBOOT_CMD[@]}" erase userdata || "${FASTBOOT_CMD[@]}" -w || true
    "${FASTBOOT_CMD[@]}" erase metadata || true
fi

log_ok "All 16 OS partitions (including boot.img) flashed successfully via fastboot!"

# --- STEP 4: POWER OFF PHONE & RESTORE CLEAN STOCK PRELOADER + LK.IMG ---
echo ""
echo -e "${BOLD}--- STEP 4: Power Off Phone & Restore Clean Stock Preloader + lk.img ---${NC}"
echo -e "${YELLOW}${BOLD}IMPORTANT: The phone MUST be completely powered off before antumbra writes the preloader and lk partitions so there are no fastboot/USB conflicts.${NC}"

"${FASTBOOT_CMD[@]}" oem poweroff >/dev/null 2>&1 || true

write_preloader_slot "preloader"        "$RESTORE_PL0_SOURCE" 1
write_preloader_slot "preloader_backup" "$RESTORE_PL1_SOURCE" 1
write_lk_slot        "lk_a"             "$RESTORE_LKA_SOURCE"
write_lk_slot        "lk_b"             "$RESTORE_LKB_SOURCE"

wait_for_brom "Reconnect powered-off Moto G05 to clear 'misc' so it will not loop into fastboot"
log_info "Clearing 'misc' partition..."
sudo "$ANTUMBRA_NEW" erase --da "$DA_FILE" "misc" >/dev/null 2>&1 || true

# --- STEP 5: BOOTLOADER LOCK GATE (UNLOCKED BY DEFAULT; LOCK ONLY WITH USER APPROVAL) ---
echo ""
echo -e "${BOLD}--- STEP 5: Final Bootloader State (Unlocked by Default) ---${NC}"
log_ok "Your Moto G05 bootloader is currently UNLOCKED and will NEVER be locked automatically."

if [[ "$IS_OLDER_FIRMWARE" -eq 1 && "$ACTION_MODE" != "RESTORE_FULL_BACKUP" ]]; then
    log_warn "ANTI-ROLLBACK GUARD: Flashed firmware ($FW_PATCH_NUM) is older than phone's original patch ($PHONE_PATCH_NUM)."
    log_warn "Relocking is disabled automatically to prevent an AVB boot failure."
    LOCK_CHOICE="unlock"
else
    echo "Recommended: Leave the bootloader UNLOCKED now, verify Android boots cleanly, and use Step 0 Option [2] ('Only lock back phone') later once tested."
    LOCK_CHOICE=""
    prompt_choice LOCK_CHOICE "Do you explicitly approve locking the bootloader now? Type 'LOCK' or 'UNLOCK' + Enter: " "lock|unlock" "l|lo|loc|lock|u|un|unl|unlo|unloc|unlock" 0
fi

if [[ "$LOCK_CHOICE" == "lock" ]]; then
    if [[ -f "$TANUKI_BOOT_BL" ]]; then
        wait_for_brom "Reconnect powered-off Moto G05 to enter clean stock fastboot for user-approved lock"
        log_info "Writing boot-bootloader.bin -> 'misc' to enter clean stock fastboot..."
        sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$DA_FILE" misc "$TANUKI_BOOT_BL" || true
        wait_for_brom "Reconnect powered-off Moto G05 to reboot into clean stock fastboot"
        sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true
        verify_fastboot_connected "clean stock fastboot user-approved lock stage"
        "${FASTBOOT_CMD[@]}" erase misc || true
        log_warn "Sending user-approved lock command — confirm with Volume Up on the phone screen if prompted."
        "${FASTBOOT_CMD[@]}" flashing lock || "${FASTBOOT_CMD[@]}" oem lock || true
        echo ""
        echo -e "${GREEN}${BOLD}======================================================================${NC}"
        echo -e "${GREEN}${BOLD}  ALL 18 PARTITIONS FLASHED & USER-APPROVED LOCK SENT!${NC}"
        echo -e "${GREEN}${BOLD}======================================================================${NC}"
        REBOOT_CHOICE=""
        prompt_choice REBOOT_CHOICE "Do you want to reboot the phone now? [Y/N]: " "[yn]" "[yn]" 1
        if [[ "$REBOOT_CHOICE" == "y" ]]; then
            "${FASTBOOT_CMD[@]}" reboot
        fi
    else
        log_warn "boot-bootloader.bin not found; boot into fastboot manually (Vol+ + Power) if you want to run 'fastboot flashing lock'."
    fi
else
    log_info "Bootloader kept UNLOCKED as requested."
    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  ALL 18 PARTITIONS FLASHED & STOCK PRELOADER/LK RESTORED (UNLOCKED)!${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    REBOOT_CHOICE=""
    prompt_choice REBOOT_CHOICE "Do you want to reboot into Android now via Download Agent? [Y/N]: " "[yn]" "[yn]" 1
    if [[ "$REBOOT_CHOICE" == "y" ]]; then
        wait_for_brom "Reconnect powered-off Moto G05 one final time to reboot into Android"
        sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || true
    else
        log_info "Unplug the USB-C cable and press Power whenever you are ready to boot into Android."
    fi
fi
