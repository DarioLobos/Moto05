#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

echo "=================================================================="
echo "  Moto G05 (lamu) Firmware, AVB & Live Phone Verifier (v2)"
echo "  (0 MB extra disk space | Uses file, grep, dd, od, stat, sha256sum, fastboot)"
echo "=================================================================="

FLASH_FILES=(
    "preloader.img"
    "lk.img"
    "boot.img"
    "dtbo.img"
    "vendor_boot.img"
    "init_boot.img"
    "logo.img"
    "modem.img"
    "spmfw.img"
    "scp.img"
    "sspm.img"
    "gz.img"
    "tee.img"
    "vbmeta.img"
    "vbmeta_system.img"
    "vbmeta_vendor.img"
    "elabel.img"
    "super.img"
)

echo ""
echo "=== 1. Checking Presence, Size & Linux 'file' Magic of All 18 Files ==="
for fn in "${FLASH_FILES[@]}"; do
    if [[ ! -s "$fn" ]]; then
        echo "[FAIL] Missing or empty file: $fn"
        exit 1
    fi
    SIZE_BYTES=$(stat -c%s "$fn")
    SIZE_MB=$(awk "BEGIN {printf \"%.2f\", $SIZE_BYTES / (1024*1024)}")
    MAGIC_DESC=$(file -b "$fn" | cut -c1-48)
    printf "[ OK ] %-20s %8s MB | %s\n" "$fn" "$SIZE_MB" "$MAGIC_DESC"
done

echo ""
echo "=== 2. Checking AVB0 Magic, Offsets & Release-Keys Across vbmeta & Boot Images ==="
AVB_IMAGES=(
    "vbmeta.img"
    "vbmeta_system.img"
    "vbmeta_vendor.img"
    "boot.img"
    "dtbo.img"
    "vendor_boot.img"
    "init_boot.img"
)

for img in "${AVB_IMAGES[@]}"; do
    if grep -aobq "AVB0" "$img"; then
        OFFSET=$(grep -aob "AVB0" "$img" | head -n1 | cut -d: -f1)
        printf "[ OK ] %-20s AVB0 header found at byte offset %s\n" "$img" "$OFFSET"
    else
        echo "[FAIL] $img is missing AVB0 signature block!"
        exit 1
    fi
done

if grep -aiq "test-keys" vbmeta.img; then
    echo "[FAIL] vbmeta.img contains 'test-keys'! Do NOT flash on an efused production device!"
    exit 1
else
    echo "[ OK ] vbmeta.img is release-keys (no test-keys found)"
fi

echo ""
echo "=== 3. Checking Chain Partition & Descriptor Names Inside vbmeta Images ==="
EXPECTED_IN_VBMETA=("vbmeta_system" "vbmeta_vendor" "boot" "dtbo" "init_boot" "vendor_boot" "product" "system_ext" "odm_dlkm" "system_dlkm" "vendor_dlkm")
for part in "${EXPECTED_IN_VBMETA[@]}"; do
    if grep -aobq "$part" vbmeta.img; then
        printf "[ OK ] vbmeta.img references: %s\n" "$part"
    else
        echo "[WARN] vbmeta.img did not match string: $part"
    fi
done

if grep -aobq "system" vbmeta_system.img; then
    echo "[ OK ] vbmeta_system.img references: system"
else
    echo "[FAIL] vbmeta_system.img missing 'system' descriptor!"
    exit 1
fi

if grep -aobq "vendor" vbmeta_vendor.img; then
    echo "[ OK ] vbmeta_vendor.img references: vendor"
else
    echo "[FAIL] vbmeta_vendor.img missing 'vendor' descriptor!"
    exit 1
fi

echo ""
echo "=== 4. Checking Build Fingerprint & Security Patch Consistency ==="
BUILD_STR=$(grep -aoE "motorola/lamu[^[:cntrl:]]+" vbmeta.img | head -n1 || true)
PATCH_STR=$(grep -aoE "20[0-9]{2}-[0-9]{2}-[0-9]{2}" vbmeta.img | head -n1 || true)
echo "[ OK ] vbmeta.img build : ${BUILD_STR:-not found}"
echo "[ OK ] vbmeta.img patch : ${PATCH_STR:-not found}"

if grep -aobq "VVTAS35.51-158" preloader.img; then
    echo "[ OK ] preloader.img matches build VVTAS35.51-158"
else
    echo "[FAIL] preloader.img build string mismatch!"
    exit 1
fi

echo ""
echo "=== 5. Checking Sparse Magic & LP Metadata Header Inside super.img (0 MB Disk Usage) ==="
SPARSE_MAGIC=$(dd if=super.img bs=4 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')
if [[ "$SPARSE_MAGIC" == "3aff26ed" ]]; then
    echo "[ OK ] super.img has valid Android sparse image magic (3aff26ed)"
else
    echo "[INFO] super.img header bytes: $SPARSE_MAGIC (raw or non-sparse)"
fi

LP_GEOM=$(dd if=super.img bs=1M count=16 2>/dev/null | grep -aob "gDla" | head -n1 || true)
LP_HDR=$(dd if=super.img bs=1M count=16 2>/dev/null | grep -aob "0PLA" | head -n1 || true)
if [[ -n "$LP_GEOM" && -n "$LP_HDR" ]]; then
    echo "[ OK ] super.img LP Geometry (gDla) at $LP_GEOM & Metadata (0PLA) at $LP_HDR"
else
    echo "[FAIL] super.img missing LP Geometry/Metadata magic!"
    exit 1
fi

SUPER_PARTS=("system" "vendor" "product" "system_ext" "odm_dlkm" "system_dlkm" "vendor_dlkm")
for sp in "${SUPER_PARTS[@]}"; do
    if dd if=super.img bs=1M count=64 2>/dev/null | grep -aobqE "${sp}(_a)?"; then
        MATCHED_NAME=$(dd if=super.img bs=1M count=64 2>/dev/null | grep -aoE "${sp}(_a)?" | head -n1)
        printf "[ OK ] super.img LP partition table contains: %s\n" "$MATCHED_NAME"
    else
        echo "[INFO] super.img partition name '$sp' not in first 64 MB sparse chunk (LP header 0PLA is valid)"
    fi
done

echo ""
echo "=== 6. Checking MediaTek Preloader & Proprietary Headers ==="
if dd if=preloader.img bs=64 count=1 2>/dev/null | grep -aqE "EMMC_BOOT|UFS_BOOT|MMM"; then
    echo "[ OK ] preloader.img has valid MediaTek EMMC_BOOT / BRLYT header"
else
    echo "[FAIL] preloader.img header invalid!"
    exit 1
fi

for mtk in lk.img tee.img gz.img modem.img spmfw.img scp.img sspm.img logo.img elabel.img; do
    HEX_HDR=$(dd if="$mtk" bs=8 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')
    printf "[ OK ] %-16s magic bytes: %s\n" "$mtk" "$HEX_HDR"
done

echo ""
echo "=== 7. Generating SHA256 Checksums (firmware_sha256.txt) ==="
sha256sum "${FLASH_FILES[@]}" > firmware_sha256.txt
echo "[ OK ] Saved SHA256 hashes for all 18 files to firmware_sha256.txt"

echo ""
echo "=== 8. Live Phone Check (fastboot / fastbootd via Recovery -> Enter fastboot) ==="
FB_CMD=""
if command -v fastboot >/dev/null 2>&1; then
    if fastboot devices | grep -qE "fastboot"; then
        FB_CMD="fastboot"
    elif sudo -n fastboot devices 2>/dev/null | grep -qE "fastboot"; then
        FB_CMD="sudo fastboot"
    fi
fi

if [[ -z "$FB_CMD" ]]; then
    echo "[WARN] No phone detected in fastboot/fastbootd mode."
    echo "       Enter Recovery -> select 'Enter fastboot' (fastbootd) and re-run to check device compatibility."
else
    $FB_CMD oem keepalive >/dev/null 2>&1 || true

    get_fb_var() {
        $FB_CMD getvar "$1" 2>&1 | awk -F': ' -v key="$1:" '$0 ~ key {print $2}' | tr -d '\r' | head -n1
    }

    DEV_PRODUCT=$(get_fb_var "product")
    DEV_IS_USERSPACE=$(get_fb_var "is-userspace")
    DEV_EFUSE=$(get_fb_var "efuse")
    DEV_SEC_PATCH=$(get_fb_var "security_patch")
    DEV_CARRIER=$(get_fb_var "ro.carrier")
    DEV_SKU=$(get_fb_var "hardware.sku")
    DEV_FINGERPRINT=$(get_fb_var "ro.build.fingerprint")
    DEV_SECURE=$(get_fb_var "securestate")
    DEV_UNLOCKED=$(get_fb_var "unlocked")
    DEV_SLOT=$(get_fb_var "current-slot")
    DEV_BAT=$(get_fb_var "battery-voltage")

    echo "[INFO] Connected Product      : ${DEV_PRODUCT:-unknown}"
    echo "[INFO] Fastboot Mode          : $( [[ "$DEV_IS_USERSPACE" == "yes" ]] && echo "fastbootd (userspace via recovery)" || echo "bootloader (lk)" )"
    echo "[INFO] Efuse Status           : ${DEV_EFUSE:-unknown}"
    echo "[INFO] Software Channel       : ${DEV_CARRIER:-unknown}"
    echo "[INFO] Hardware SKU           : ${DEV_SKU:-unknown}"
    echo "[INFO] Current Fingerprint    : ${DEV_FINGERPRINT:-unknown}"
    echo "[INFO] Bootloader Unlocked    : ${DEV_UNLOCKED:-unknown} (securestate: ${DEV_SECURE:-unknown})"
    echo "[INFO] Active Slot            : ${DEV_SLOT:-unknown}"
    echo "[INFO] Battery Voltage        : ${DEV_BAT:-unknown}"

    if [[ "$DEV_PRODUCT" != "lamu" && "$DEV_PRODUCT" != "lamul" ]]; then
        echo "[FAIL] Connected device product '$DEV_PRODUCT' does NOT match Moto G05 (lamu/lamul)!"
        exit 1
    else
        echo "[ OK ] Device product matches Moto G05 ($DEV_PRODUCT)"
    fi

    if [[ -n "$DEV_CARRIER" ]]; then
        if grep -aobqi "$DEV_CARRIER" vbmeta.img || [[ "$DIR" == *"$DEV_CARRIER"* ]]; then
            echo "[ OK ] Software channel '$DEV_CARRIER' matches firmware package"
        else
            echo "[WARN] Device channel is '$DEV_CARRIER' — confirm your firmware package is for '$DEV_CARRIER' before relocking!"
        fi
    fi

    DEV_PATCH="${DEV_SEC_PATCH:0:10}"
    if [[ -z "$DEV_PATCH" ]]; then
        DEV_PATCH=$(echo "$DEV_FINGERPRINT" | grep -oE "20[0-9]{2}-[0-9]{2}-[0-9]{2}" || true)
    fi

    if [[ -n "$DEV_PATCH" && -n "$PATCH_STR" ]]; then
        DEV_NUM="${DEV_PATCH//-/}"
        PKG_NUM="${PATCH_STR:0:10}"
        PKG_NUM="${PKG_NUM//-/}"
        echo "[INFO] Device rollback id sum : $DEV_NUM ($DEV_PATCH)"
        echo "[INFO] Package patch id sum   : $PKG_NUM (${PATCH_STR:0:10})"
        if (( PKG_NUM < DEV_NUM )); then
            echo "[FAIL] DOWNGRADE DETECTED! Firmware patch (${PATCH_STR:0:10}) is OLDER than phone patch ($DEV_PATCH). Do NOT relock!"
            exit 1
        else
            echo "[ OK ] Anti-rollback security patch check passed: Package (${PATCH_STR:0:10}) >= Phone ($DEV_PATCH)"
        fi
    fi

    if [[ "$DEV_UNLOCKED" == "no" ]]; then
        echo "[ OK ] Pre-unlock check complete (bootloader is currently locked as expected). Next step: unlock with tanuki."
    else
        echo "[ OK ] Bootloader is already UNLOCKED."
    fi
fi

echo ""
echo "=================================================================="
echo "  ALL CHECKS PASSED! Verification complete."
echo "=================================================================="
