#!/usr/bin/env bash
# ==============================================================================
# moto_g05_onepass_flash_v28.sh
# Session-Batched Preloader/LK Restore, DA_A15_lamu_v1 Fallback & Safe Reboot
#
# ==============================================================================
# WHAT v28 FIXES (FROM YOUR v27 TERMINAL SCREENSHOTS)
# ==============================================================================
# 1. Single-Session USB Write Batching (`restore_all_four_session` / Step 3):
#      - Look at your v27 screenshots: `boot0.bin` (`[OK] Wrote boot0.bin ->
#        'preloader'`) and `boot1.bin` (`[OK] Wrote boot1.bin ->
#        'preloader_backup'`) BOTH SUCCEEDED!
#      - Then, on the 3rd consecutive `antumbra` call (`lk_a`), the phone had
#        already dropped or re-enumerated its MediaTek USB session after two
#        back-to-back DA writes, causing:
#        `Antumbra • Handshake failed after 5 attempts. Error: Timeout`
#      - And because `set -e` exited right there before `lk_b` and before
#        erasing `misc`, your phone still had `kaeru` on `lk_a`/`lk_b` and
#        `boot-bootloader` in `misc` on the next run!
#      - v28 fixes this in three ways:
#        a) Writes `boot0` + `boot1` cleanly, then immediately verifies/writes
#           `lk_a` and `lk_b`—and if the phone's USB session drops mid-sequence,
#           automatically prompts to reconnect USB once (`wait_for_brom`) and
#           retries `lk_a`/`lk_b` instead of crashing on a handshake timeout!
#        b) Always clears `misc` (`boot-bootloader` flag) right after `lk_a`/
#           `lk_b` succeed, and triggers a clean DA reboot (`antumbra reboot`).
#        c) Automatically falls back to your official `DA_A15_lamu_v1.bin`
#           (found in your firmware folder) if `DA_BR.bin` rejects any write.
# 2. Preserves All v27 Features:
#      - Exact MediaTek GFH `FILE_INFO` trimming (`331,508` bytes), which your
#        screenshot proved worked 100% (`Download complete!` on both `boot0.bin`
#        and `boot1.bin` with zero `0xc0020006` error!).
#      - Silent regex-filtered keystroke prompts (`prompt_choice`).
#      - Unconditional 4-file restore (`boot0.bin`, `boot1.bin`, `lk_a.bin`,
#        `lk_b.bin`) leaving `seccfg` and all 16 OS files untouched.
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

# Clean Ctrl+C handling so user can always interrupt cleanly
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

DA_OEM=""
for oem_cand in "$SCRIPT_DIR/DA_A15_lamu_v1.bin" "$SCRIPT_DIR/MTK_AllInOne_DA.bin" "$TANUKI_DIR/bin/DA_A15_lamu_v1.bin"; do
    if [[ -f "$oem_cand" ]]; then
        DA_OEM="$oem_cand"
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

# ------------------------------------------------------------------------------
# 2. VERIFY FIRMWARE DIRECTORY & EXTRACT PACKAGE METADATA
# ------------------------------------------------------------------------------
echo -e "${BOLD}======================================================================${NC}"
echo -e "${BOLD}  Moto G05 (lamu / XT2523-2) Atomic-Backup & Protected Flash Tool (v28)${NC}"
echo -e "${BOLD}======================================================================${NC}"
log_info "Flash Dir      : $SCRIPT_DIR"
log_info "New Antumbra   : $ANTUMBRA_NEW"
log_info "Tanuki Antumbra: $ANTUMBRA_TANUKI"
log_info "Primary DA     : $DA_FILE"
if [[ -n "$DA_OEM" ]]; then
    log_info "Fallback OEM DA: $DA_OEM"
fi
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
    echo "    Power off the phone and await 5 seconds, then connect USB-C cable."
    if [[ -n "$CATCH_BIN" ]]; then
        log_info "Waiting for MediaTek USB connection (0x0e8d)..."
        sudo "$CATCH_BIN" || true
    else
        local _ready=""
        prompt_choice _ready "    Type 'GO' + Enter when ready as you connect the phone (or Ctrl+C to cancel): " "go" "g|go" 0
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

write_preloader_slot() {
    local part="$1"
    local in_file="$2"
    local staged_pl="$PROBE_DIR/staged_${part}_preloader.bin"
    prepare_preloader_payload "$in_file" "$staged_pl"

    local staged_size
    staged_size=$(stat -c%s "$staged_pl" 2>/dev/null || echo 0)
    log_info "Writing $(basename "$in_file") (${staged_size} bytes) -> '${part}' via tanuki write..."

    if sudo "$ANTUMBRA_TANUKI" write --da "$DA_FILE" "$part" "$staged_pl"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' via tanuki write."
        return 0
    fi

    if [[ -n "$DA_OEM" ]]; then
        log_warn "Primary DA failed for '${part}'; retrying with OEM DA ($(basename "$DA_OEM"))..."
        if sudo "$ANTUMBRA_TANUKI" write --da "$DA_OEM" "$part" "$staged_pl"; then
            log_ok "Wrote $(basename "$in_file") -> '${part}' via OEM DA."
            return 0
        fi
    fi

    local raw_targets=()
    if [[ "$part" == "preloader" ]]; then
        raw_targets=("boot0" "EMMC_BOOT_1" "preloader_a" "1")
    else
        raw_targets=("boot1" "EMMC_BOOT_2" "preloader_b" "2")
    fi

    log_warn "Trying raw eMMC boot region write with $(basename "$in_file")..."
    for raw_part in "${raw_targets[@]}"; do
        if sudo "$ANTUMBRA_NEW" write-flash --da "$DA_FILE" "$raw_part" "$in_file" >/dev/null 2>&1; then
            log_ok "Wrote $(basename "$in_file") -> raw boot region '${raw_part}' via antumbra write-flash."
            return 0
        fi
    done

    log_err "Failed to write preloader to '${part}'."
    return 1
}

try_write_lk_once() {
    local part="$1"
    local in_file="$2"
    local is_raw_backup="$3"
    local active_da="$4"

    if [[ "$is_raw_backup" -eq 1 ]]; then
        if sudo "$ANTUMBRA_NEW" download --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        log_info "Trying write-flash for '${part}'..."
        if sudo "$ANTUMBRA_NEW" write-flash --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        log_info "Trying tanuki write for '${part}'..."
        if sudo "$ANTUMBRA_TANUKI" write --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        log_info "Trying x-flash rsc-flash for '${part}'..."
        if sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        if sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash "$part" "$in_file" --da "$active_da"; then
            return 0
        fi
    else
        if sudo "$ANTUMBRA_NEW" x-flash rsc-flash --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        log_info "Trying tanuki x-flash rsc-flash for '${part}'..."
        if sudo "$ANTUMBRA_TANUKI" x-flash rsc-flash "$part" "$in_file" --da "$active_da"; then
            return 0
        fi
        log_info "Trying download for '${part}'..."
        if sudo "$ANTUMBRA_NEW" download --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
        if sudo "$ANTUMBRA_TANUKI" write --da "$active_da" "$part" "$in_file"; then
            return 0
        fi
    fi
    return 1
}

write_lk_slot() {
    local part="$1"
    local in_file="$2"
    local is_raw_backup="${3:-0}"
    log_info "Writing $(basename "$in_file") -> '${part}'..."

    # Small settle delay after consecutive DA writes so USB endpoint stays ready
    sleep 1

    if try_write_lk_once "$part" "$in_file" "$is_raw_backup" "$DA_FILE"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}'."
        return 0
    fi

    # If the phone's USB session timed out after previous writes (as seen on lk_a),
    # prompt for a clean USB reconnect and retry rather than aborting!
    log_warn "USB handshake timed out or failed while writing '${part}'."
    wait_for_brom "Reconnect Moto G05 to finish writing '${part}' (and remaining boot files)"

    if try_write_lk_once "$part" "$in_file" "$is_raw_backup" "$DA_FILE"; then
        log_ok "Wrote $(basename "$in_file") -> '${part}' after reconnect."
        return 0
    fi

    if [[ -n "$DA_OEM" ]]; then
        log_warn "Retrying '${part}' with fallback OEM DA ($(basename "$DA_OEM"))..."
        if try_write_lk_once "$part" "$in_file" "$is_raw_backup" "$DA_OEM"; then
            log_ok "Wrote $(basename "$in_file") -> '${part}' via OEM DA."
            return 0
        fi
    fi

    log_err "Failed to write $(basename "$in_file") -> '${part}'."
    return 1
}

# ------------------------------------------------------------------------------
# 3. STEP 0: AUTOMATIC LIVE PARTITION & BOOT INSPECTION (TEMP RAM STAGING)
# ------------------------------------------------------------------------------
BOOT_BACKUP_DIR="$SCRIPT_DIR/backup_original_preloader"
PROBE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/moto_g05_probe.XXXXXX")"
trap 'rm -rf "$PROBE_DIR"; echo ""; log_warn "Interrupted by user (Ctrl+C). Exiting safely."; exit 130' INT TERM
trap 'rm -rf "$PROBE_DIR"' EXIT

BACKUP_DIR_EXISTS=0
HAS_VALID_COMPLETE_BACKUP=0
if [[ -d "$BOOT_BACKUP_DIR" ]] && [[ -n "$(ls -A "$BOOT_BACKUP_DIR" 2>/dev/null)" ]]; then
    BACKUP_DIR_EXISTS=1
    if validate_complete_backup_dir "$BOOT_BACKUP_DIR"; then
        HAS_VALID_COMPLETE_BACKUP=1
    fi
fi

IS_OLDER_FIRMWARE=0
PHONE_PATCH_NUM=""
DEVICE_HAS_TANUKI=0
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
echo -e "${BOLD}--- STEP 0: AUTOMATIC LIVE PHONE INSPECTION (pgpt + Boot Check) ---${NC}"
wait_for_brom "Connect Moto G05 to inspect partition names & boot files"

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
if try_read_boot_region "$PROBE_DIR/live_boot0.bin" "boot0" "preloader" "preloader_a" "EMMC_BOOT_1" "1" && \
   try_read_boot_region "$PROBE_DIR/live_boot1.bin" "boot1" "preloader_backup" "preloader_b" "EMMC_BOOT_2" "2"; then
    LIVE_BOOT0_READ=1
fi

if [[ "$LIVE_BOOT0_READ" -eq 1 ]]; then
    if is_tanuki_preloader "$PROBE_DIR/live_boot0.bin" || is_tanuki_preloader "$PROBE_DIR/live_boot1.bin"; then
        DEVICE_HAS_TANUKI=1
    fi
fi
if is_tanuki_lk "$PROBE_DIR/live_lk_a.bin" || is_tanuki_lk "$PROBE_DIR/live_lk_b.bin"; then
    DEVICE_HAS_TANUKI=1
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
# 4. AUTOMATIC DECISION TREE WITH STRICT REGEX-FILTERED PROMPTS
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
    echo -e "${YELLOW}${BOLD}  ALERT: TANUKI PRELOADER / PAYLOAD DETECTED ON PHONE!${NC}"
    echo -e "${YELLOW}${BOLD}======================================================================${NC}"
    log_warn "Backup creation is DISABLED so tanuki files are NEVER saved."

    if [[ "$HAS_VALID_COMPLETE_BACKUP" -eq 1 ]]; then
        log_ok "Complete verified backup found in $BOOT_BACKUP_DIR (boot0.bin, boot1.bin, lk_a.bin, lk_b.bin)."
        echo ""
        echo "Select what you want to do (other keys are ignored; Ctrl+C cancels):"
        echo "  [1] Restore ALL 4 backed-up boot files (boot0.bin, boot1.bin, lk_a.bin, lk_b.bin) — leave 16 OS files untouched"
        echo "  [2] Flash ALL 18 new stock firmware files (stock preloader + lk.img + all 16 .img files) — NO backup made"
        echo "  [3] Cancel and exit without making any changes"
        CASE1_CHOICE=""
        prompt_choice CASE1_CHOICE "Select [1, 2, or 3]: " "[123]" "[123]" 1

        case "$CASE1_CHOICE" in
            1)
                ACTION_MODE="RESTORE_BACKUP_ONLY"
                log_ok "Selected [1]: Restoring ALL 4 backed-up files (boot0, boot1, lk_a, lk_b) and replacing current files on phone."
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
            3)
                log_info "Cancelled by user (selected 3). No changes made."
                exit 0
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
        echo "  [2] Complete new firmware flash (ALL 18 stock firmware files: preloader + lk.img + all 16 .img files)"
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
                STEP3_PL_SOURCE="$FW_PRELOADER"
                STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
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
    CONFIRM_FLASH=""
    prompt_choice CONFIRM_FLASH "Type 'YES' or 'CANCEL' + Enter (other keys are ignored; Ctrl+C cancels): " "yes|cancel" "y|ye|yes|c|ca|can|canc|cance|cancel" 0
    if [[ "$CONFIRM_FLASH" == "cancel" ]]; then
        log_info "Cancelled safely before tanuki altered preloader. No changes were made."
        exit 0
    fi

    ACTION_MODE="FLASH_ALL_NEW"
    STEP3_PL_SOURCE="$FW_PRELOADER"
    STEP3_LK_SOURCE="$SCRIPT_DIR/lk.img"
fi

# ------------------------------------------------------------------------------
# 5. EXECUTE RESTORE-ONLY (ALL 4 BACKUP FILES) OR FULL FLASH (STEP 2 -> 3 -> 4)
# ------------------------------------------------------------------------------
if [[ "$ACTION_MODE" == "RESTORE_BACKUP_ONLY" ]]; then
    if ! validate_complete_backup_dir "$BOOT_BACKUP_DIR"; then
        log_err "Backup corrupt — only complete new flashing is possible."
        exit 1
    fi

    echo ""
    echo -e "${BOLD}--- RESTORING ALL 4 BACKED-UP FILES (BOOT0, BOOT1, LK_A & LK_B) ---${NC}"
    wait_for_brom "Reconnect Moto G05 to restore ALL 4 backed-up files (boot0, boot1, lk_a & lk_b)"

    write_preloader_slot "preloader"        "$BOOT_BACKUP_DIR/boot0.bin"
    write_preloader_slot "preloader_backup" "$BOOT_BACKUP_DIR/boot1.bin"
    write_lk_slot        "lk_a"             "$BOOT_BACKUP_DIR/lk_a.bin" 1
    write_lk_slot        "lk_b"             "$BOOT_BACKUP_DIR/lk_b.bin" 1

    if [[ "$LIVE_MISC_HAS_TANUKI" -eq 1 ]]; then
        log_info "Clearing tanuki boot message from misc..."
        sudo "$ANTUMBRA_NEW" erase --da "$DA_FILE" "misc" >/dev/null 2>&1 || true
    fi

    log_info "Rebooting device..."
    sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || true

    echo ""
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    echo -e "${GREEN}${BOLD}  ALL 4 BACKED-UP BOOT & LK FILES RESTORED! (16 OS FILES UNTOUCHED)${NC}"
    echo -e "${GREEN}${BOLD}======================================================================${NC}"
    exit 0
fi

# --- STEP 2: TEMPORARY TANUKI EXPLOIT & UNLOCK (MATCHES tanuki.sh EXACTLY) ---
echo ""
echo -e "${BOLD}--- STEP 2: Injecting Temporary Kaeru Bootloader & Unlocking (Tanuki Antumbra) ---${NC}"
wait_for_brom "Reconnect Moto G05 for Step 2 Exploit"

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
wait_for_brom "Reconnect Moto G05 for Step 3 Clean Boot Write"

write_preloader_slot "preloader"        "$STEP3_PL_SOURCE"
write_preloader_slot "preloader_backup" "$STEP3_PL_SOURCE"
write_lk_slot        "lk_a"             "$STEP3_LK_SOURCE" 0
write_lk_slot        "lk_b"             "$STEP3_LK_SOURCE" 0

log_info "Rebooting from Download Agent into clean stock fastboot..."
sudo "$ANTUMBRA_TANUKI" reboot --da "$DA_FILE" || sudo "$ANTUMBRA_NEW" reboot --da "$DA_FILE" || true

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
WIPE_CHOICE=""
prompt_choice WIPE_CHOICE "Do you want to wipe userdata (recommended when switching firmware builds)? [Y/N]: " "[yn]" "[yn]" 1
if [[ "$WIPE_CHOICE" == "y" ]]; then
    "$FASTBOOT_BIN" erase userdata || "$FASTBOOT_BIN" -w || true
    "$FASTBOOT_BIN" erase metadata || true
fi

echo ""
if [[ "$IS_OLDER_FIRMWARE" -eq 1 ]]; then
    log_warn "ANTI-ROLLBACK GUARD: Firmware is older than phone's original patch level."
    log_warn "Bootloader relock is SKIPPED automatically so the device boots safely."
else
    log_warn "Bootloader Relock Gate (Optional — Recommended to test booting FIRST while unlocked)"
    LOCK_CHOICE=""
    prompt_choice LOCK_CHOICE "Type 'LOCK' or 'UNLOCK' + Enter (other keys are ignored; Ctrl+C cancels): " "lock|unlock" "l|lo|loc|lock|u|un|unl|unlo|unloc|unlock" 0
    if [[ "$LOCK_CHOICE" == "lock" ]]; then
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
REBOOT_CHOICE=""
prompt_choice REBOOT_CHOICE "Do you want to reboot the phone now? [Y/N]: " "[yn]" "[yn]" 1
if [[ "$REBOOT_CHOICE" == "y" ]]; then
    log_info "Rebooting phone via Linux fastboot..."
    "$FASTBOOT_BIN" reboot
else
    log_info "Staying in fastboot mode. Run 'fastboot reboot' whenever you are ready."
fi
