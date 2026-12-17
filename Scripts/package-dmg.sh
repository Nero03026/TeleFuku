#!/usr/bin/env bash
# Builds a 100% self-contained Release TeleFuku.app targeting macOS 14.0+ (arm64)
# statically linked against Vendor/freerdp/lib/*.a (OpenSSL 3.5 + FreeRDP 3.34 + Apple VideoToolbox)
# with ZERO external Homebrew dylibs, and packages it into both:
#   - dist/TeleFuku-<VERSION>-arm64.dmg (drag-to-Applications disk image)
#   - dist/TeleFuku-<VERSION>-arm64.pkg (one-click macOS Installer package)

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0}"
MIN_MACOS="14.0"
ARCH="$(uname -m)"
DIST_DIR="${ROOT_DIR}/dist"
STAGE_DIR="${DIST_DIR}/staging"
DMG_STAGE="${DIST_DIR}/dmg-root"
RW_DMG="${DIST_DIR}/TeleFuku-${VERSION}-temp.dmg"
BUILD_DIR="${ROOT_DIR}/build-release"
APP_NAME="TeleFuku.app"
VOLUME_NAME="TeleFuku ${VERSION}"
DMG_OUT="${DIST_DIR}/TeleFuku-${VERSION}-${ARCH}.dmg"
PKG_OUT="${DIST_DIR}/TeleFuku-${VERSION}-${ARCH}.pkg"
DMG_RES_DIR="${ROOT_DIR}/TeleFuku/Resources/dmg"
MASCOT_IMG="${ROOT_DIR}/TeleFuku/Resources/AppIcon-source.png"
BG_PNG="${DMG_RES_DIR}/dmg_background.png"
MOUNT_DEVICE=""

cleanup() {
    if [ -n "${MOUNT_DEVICE:-}" ]; then
        hdiutil detach "${MOUNT_DEVICE}" -quiet 2>/dev/null || hdiutil detach "${MOUNT_DEVICE}" -force -quiet 2>/dev/null || true
    fi
    rm -f "${RW_DMG}"
    rm -rf "${DMG_STAGE}"
}
trap cleanup EXIT

if [ ! -f "${ROOT_DIR}/Vendor/freerdp/lib/libfreerdp3.a" ] || [ ! -f "${ROOT_DIR}/Vendor/freerdp/lib/libcrypto.a" ]; then
    echo "ERROR: Static libraries not found in Vendor/freerdp/lib. Run Scripts/build-freerdp-static.sh first." >&2
    exit 1
fi

echo "==> [1/6] Generating Xcode project and building Release ${APP_NAME} (macOS ${MIN_MACOS}+ ${ARCH})..."
cd "${ROOT_DIR}"
xcodegen generate
xcodebuild \
    -project TeleFuku.xcodeproj \
    -scheme TeleFuku \
    -configuration Release \
    -derivedDataPath "${BUILD_DIR}" \
    CODE_SIGN_IDENTITY="-" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    build | tail -n 20

BUILT_APP="${BUILD_DIR}/Build/Products/Release/${APP_NAME}"
if [ ! -d "${BUILT_APP}" ]; then
    echo "ERROR: Built app not found at ${BUILT_APP}" >&2
    exit 1
fi

echo "==> [2/6] Staging ${APP_NAME} and verifying zero external dylibs & macOS ${MIN_MACOS} compatibility..."
rm -rf "${STAGE_DIR}" "${DMG_STAGE}" "${DMG_OUT}" "${PKG_OUT}"
mkdir -p "${STAGE_DIR}" "${DMG_STAGE}"
cp -R "${BUILT_APP}" "${STAGE_DIR}/${APP_NAME}"

STAGED_APP="${STAGE_DIR}/${APP_NAME}"
MAIN_BIN="${STAGED_APP}/Contents/MacOS/TeleFuku"

python3 - "${MAIN_BIN}" "${MIN_MACOS}" << 'PYEOF'
import re, subprocess, sys

main_bin = sys.argv[1]
expected_minos = sys.argv[2]

def run(cmd):
    return subprocess.check_output(cmd, text=True)

# 1. Verify ZERO non-system dynamic libraries (only /System/Library/ and /usr/lib/)
otool_L = run(["otool", "-L", main_bin])
non_system = []
for line in otool_L.splitlines()[1:]:
    line = line.strip()
    if not line:
        continue
    path = line.split(" (compatibility version")[0].strip()
    if not (path.startswith("/System/Library/") or path.startswith("/usr/lib/")):
        non_system.append(path)

if non_system:
    raise RuntimeError(f"Non-system dylib dependencies found in {main_bin}: {non_system}")

# 2. Verify LC_BUILD_VERSION minos == expected_minos (e.g. 14.0)
otool_l = run(["otool", "-l", main_bin])
minos_matches = re.findall(r"cmd LC_BUILD_VERSION[\s\S]{0,200}?minos\s+([0-9.]+)", otool_l)
if not minos_matches:
    raise RuntimeError(f"Could not find LC_BUILD_VERSION minos in {main_bin}")
for m in minos_matches:
    if m != expected_minos:
        raise RuntimeError(f"Expected minos={expected_minos}, got minos={m} in {main_bin}")

print(f"Verified: 0 external/Homebrew dylibs! All linked libraries are macOS system frameworks.")
print(f"Verified: LC_BUILD_VERSION minos={minos_matches[0]} (compatible with macOS {expected_minos}+).")
PYEOF

echo "==> [3/6] Code signing ${APP_NAME}..."
# For cross-Mac distribution: ONLY auto-select a paid "Developer ID Application" certificate.
# Never auto-select local "Apple Development" certificates (which fail AMFI/Gatekeeper on other Macs).
# Fall back to Ad-hoc "-" unless overridden via TELEFUKU_SIGN_IDENTITY.
SIGN_ID="${TELEFUKU_SIGN_IDENTITY:-}"
if [ -z "${SIGN_ID}" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [ -z "${SIGN_ID}" ]; then
    SIGN_ID="-"
fi
echo "    Using signing identity: ${SIGN_ID}"

SIGN_ARGS=(--force --sign "${SIGN_ID}" --entitlements "${ROOT_DIR}/TeleFuku/Resources/TeleFuku.entitlements")
if [ "${SIGN_ID}" = "-" ]; then
    SIGN_ARGS+=(--timestamp=none)
else
    SIGN_ARGS+=(--options runtime --timestamp)
fi

codesign "${SIGN_ARGS[@]}" "${STAGED_APP}"

echo "==> [4/6] Verifying bundle code signature..."
codesign --verify --deep --strict --verbose=2 "${STAGED_APP}"

echo "==> [5/6] Building styled drag-to-Applications DMG (${DMG_OUT})..."
mkdir -p "${DMG_RES_DIR}" "${DMG_STAGE}/.background"
if [ -f "${ROOT_DIR}/Scripts/generate-dmg-bg.swift" ] && [ -f "${MASCOT_IMG}" ]; then
    swift "${ROOT_DIR}/Scripts/generate-dmg-bg.swift" "${MASCOT_IMG}" "${BG_PNG}" "${VERSION}"
fi

ditto "${STAGED_APP}" "${DMG_STAGE}/${APP_NAME}"
ln -s /Applications "${DMG_STAGE}/Applications"

if [ -f "${BG_PNG}" ]; then
    cp "${BG_PNG}" "${DMG_STAGE}/.background/background.png"
fi

if [ -f "${ROOT_DIR}/TeleFuku/Resources/AppIcon.icns" ]; then
    cp "${ROOT_DIR}/TeleFuku/Resources/AppIcon.icns" "${DMG_STAGE}/.VolumeIcon.icns"
elif [ -f "${STAGED_APP}/Contents/Resources/AppIcon.icns" ]; then
    cp "${STAGED_APP}/Contents/Resources/AppIcon.icns" "${DMG_STAGE}/.VolumeIcon.icns"
fi

if [ -d "/Volumes/${VOLUME_NAME}" ]; then
    hdiutil detach "/Volumes/${VOLUME_NAME}" -quiet 2>/dev/null || true
fi

STAGING_KB="$(du -sk "${DMG_STAGE}" | awk '{print $1}')"
DMG_MB=$(( (STAGING_KB / 1024) + 32 ))

rm -f "${RW_DMG}"
hdiutil create \
    -volname "${VOLUME_NAME}" \
    -srcfolder "${DMG_STAGE}" \
    -size "${DMG_MB}m" \
    -fs HFS+ \
    -format UDRW \
    -ov \
    "${RW_DMG}"

ATTACH_OUTPUT="$(hdiutil attach -readwrite -noverify -noautoopen "${RW_DMG}")"
MOUNT_DEVICE="$(echo "${ATTACH_OUTPUT}" | awk '/Apple_HFS|GUID_partition_scheme/ {if ($1 ~ /^\/dev\/disk/) {dev=$1}} END {print dev}')"
MOUNT_DIR="$(echo "${ATTACH_OUTPUT}" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"

if [ -z "${MOUNT_DIR}" ] || [ ! -d "${MOUNT_DIR}" ]; then
    echo "ERROR: Failed to determine mounted DMG path." >&2
    echo "${ATTACH_OUTPUT}" >&2
    exit 1
fi

chflags hidden "${MOUNT_DIR}/.background" 2>/dev/null || true
if [ -f "${MOUNT_DIR}/.VolumeIcon.icns" ]; then
    chflags hidden "${MOUNT_DIR}/.VolumeIcon.icns" 2>/dev/null || true
    if command -v SetFile >/dev/null 2>&1; then
        SetFile -a C "${MOUNT_DIR}" 2>/dev/null || true
    elif xcrun -f SetFile >/dev/null 2>&1; then
        xcrun SetFile -a C "${MOUNT_DIR}" 2>/dev/null || true
    fi
fi

# Style the Finder window (660x440 content area + 28px titlebar)
osascript <<EOF
tell application "Finder"
    tell disk "${VOLUME_NAME}"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {200, 140, 860, 608}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 96
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.png"
        set position of item "${APP_NAME}" of container window to {175, 250}
        set position of item "Applications" of container window to {485, 250}
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
EOF

rm -rf "${MOUNT_DIR}/.fseventsd" "${MOUNT_DIR}/.Trashes" 2>/dev/null || true
sync
sleep 1

for attempt in 1 2 3 4 5; do
    if hdiutil detach "${MOUNT_DEVICE}" -quiet 2>/dev/null; then
        MOUNT_DEVICE=""
        break
    fi
    sleep 1
done

if [ -n "${MOUNT_DEVICE}" ]; then
    hdiutil detach "${MOUNT_DEVICE}" -force -quiet
    MOUNT_DEVICE=""
fi

hdiutil convert "${RW_DMG}" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "${DMG_OUT}"

rm -f "${RW_DMG}"
hdiutil verify "${DMG_OUT}"

echo "==> [6/6] Building one-click macOS PKG installer (${PKG_OUT})..."
PKG_SIGN_ID="${TELEFUKU_PKG_SIGN_IDENTITY:-}"
if [ -z "${PKG_SIGN_ID}" ]; then
    PKG_SIGN_ID="$(security find-identity -v -p basic 2>/dev/null | grep "Developer ID Installer" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

PKG_ARGS=(
    --component "${STAGED_APP}"
    --install-location "/Applications"
    --identifier "com.telefuku.client.pkg"
    --version "${VERSION}"
)
if [ -n "${PKG_SIGN_ID}" ]; then
    echo "    Signing PKG with: ${PKG_SIGN_ID}"
    PKG_ARGS+=(--sign "${PKG_SIGN_ID}")
fi
pkgbuild "${PKG_ARGS[@]}" "${PKG_OUT}"

rm -rf "${DMG_STAGE}"

echo ""
echo "==> Packaging complete!"
ls -lh "${DMG_OUT}" "${PKG_OUT}"
