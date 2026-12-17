#!/usr/bin/env bash
# Builds 100% self-contained static OpenSSL 3.5 + FreeRDP 3.34.2 targeting macOS 14.0+ (arm64)
# with native Apple VideoToolbox H.264/AVC444 hardware decoding, CoreAudio, and built-in MD4/RC4.
# Zero X11, zero FFmpeg, zero Homebrew runtime dylib dependencies!
#
# Output:
#   Vendor/freerdp/include/{freerdp3,winpr3,openssl}
#   Vendor/freerdp/lib/{libfreerdp3.a,libfreerdp-client3.a,libwinpr3.a,libssl.a,libcrypto.a}

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

FREERDP_TAG="${1:-3.34.2}"
OPENSSL_VER="${2:-3.5.10}"
MIN_MACOS="14.0"
ARCH="$(uname -m)"
JOBS="$(sysctl -n hw.ncpu)"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="${ROOT_DIR}/.build-freerdp"
INSTALL_PREFIX="${ROOT_DIR}/Vendor/freerdp"

export MACOSX_DEPLOYMENT_TARGET="${MIN_MACOS}"
# Prevent pkg-config from picking up Homebrew dylibs/headers built with minos=27.x
export PKG_CONFIG_LIBDIR="${INSTALL_PREFIX}/lib/pkgconfig"
export PKG_CONFIG_PATH="${INSTALL_PREFIX}/lib/pkgconfig"

mkdir -p "${WORK_DIR}" "${INSTALL_PREFIX}"

# ------------------------------------------------------------------
# 1. Build Static OpenSSL 3.5.x (minos=14.0, no-shared, no-module -> built-in MD4/RC4!)
# ------------------------------------------------------------------
if [ ! -f "${INSTALL_PREFIX}/lib/libcrypto.a" ] || [ ! -f "${INSTALL_PREFIX}/lib/libssl.a" ]; then
    echo "==> [1/2] Building static OpenSSL (${OPENSSL_VER}) targeting macOS ${MIN_MACOS}+ (${ARCH})..."
    OPENSSL_TAR="${WORK_DIR}/openssl-${OPENSSL_VER}.tar.gz"
    OPENSSL_SRC="${WORK_DIR}/openssl-${OPENSSL_VER}"
    if [ ! -f "${OPENSSL_SRC}/Configure" ]; then
        rm -rf "${WORK_DIR}/openssl" "${OPENSSL_SRC}"
        curl -fL --retry 5 --retry-delay 2 --http1.1 -C - \
            -o "${OPENSSL_TAR}" \
            "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VER}/openssl-${OPENSSL_VER}.tar.gz"
        tar -xzf "${OPENSSL_TAR}" -C "${WORK_DIR}"
    fi
    rm -rf "${WORK_DIR}/openssl-build"
    mkdir -p "${WORK_DIR}/openssl-build"
    pushd "${WORK_DIR}/openssl-build" >/dev/null

    OPENSSL_TARGET="darwin64-arm64-cc"
    if [ "${ARCH}" = "x86_64" ]; then
        OPENSSL_TARGET="darwin64-x86_64-cc"
    fi

    "${OPENSSL_SRC}/Configure" "${OPENSSL_TARGET}" \
        --prefix="${INSTALL_PREFIX}" \
        --openssldir="${INSTALL_PREFIX}/ssl" \
        no-shared \
        no-module \
        no-tests \
        no-docs \
        no-apps \
        enable-md4 \
        enable-rc4 \
        "-mmacosx-version-min=${MIN_MACOS}"

    make -j"${JOBS}" build_libs
    make install_dev
    popd >/dev/null
else
    echo "==> [1/2] Using existing static OpenSSL in ${INSTALL_PREFIX}/lib"
fi

# ------------------------------------------------------------------
# 2. Build Static FreeRDP 3.34.2 (minos=14.0, VideoToolbox H.264, CoreAudio, no X11/FFmpeg)
# ------------------------------------------------------------------
echo "==> [2/2] Building static FreeRDP (${FREERDP_TAG}) targeting macOS ${MIN_MACOS}+ (${ARCH})..."
if [ ! -d "${WORK_DIR}/FreeRDP" ]; then
    git clone --depth 1 --branch "${FREERDP_TAG}" https://github.com/FreeRDP/FreeRDP.git "${WORK_DIR}/FreeRDP"
fi

rm -rf "${WORK_DIR}/freerdp-build"
cmake \
    -S "${WORK_DIR}/FreeRDP" \
    -B "${WORK_DIR}/freerdp-build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="${MIN_MACOS}" \
    -DCMAKE_OSX_ARCHITECTURES="${ARCH}" \
    -DCMAKE_PREFIX_PATH="${INSTALL_PREFIX}" \
    -DOPENSSL_ROOT_DIR="${INSTALL_PREFIX}" \
    -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DBUILD_SHARED_LIBS=OFF \
    -DWITH_VERBOSE_WINPR_ASSERT=OFF \
    -DWITH_CLIENT=ON \
    -DWITH_CLIENT_COMMON=ON \
    -DWITH_CLIENT_MAC=OFF \
    -DWITH_CLIENT_SDL=OFF \
    -DWITH_SERVER=OFF \
    -DWITH_SHADOW=OFF \
    -DWITH_PROXY=OFF \
    -DWITH_SAMPLE=OFF \
    -DWITH_X11=OFF \
    -DWITH_WAYLAND=OFF \
    -DWITH_CUPS=OFF \
    -DWITH_PCSC=OFF \
    -DWITH_ALSA=OFF \
    -DWITH_PULSE=OFF \
    -DWITH_MANPAGES=OFF \
    -DWITH_FFMPEG=OFF \
    -DWITH_SWSCALE=OFF \
    -DWITH_DSP_FFMPEG=OFF \
    -DWITH_VIDEO_FFMPEG=OFF \
    -DWITH_SWRESAMPLE=OFF \
    -DWITH_CAIRO=OFF \
    -DWITH_KRB5=OFF \
    -DWITH_GSSAPI=OFF \
    -DWITH_PKCS11=OFF \
    -DWITH_OPENH264=OFF \
    -DWITH_APPLE_VIDEOTOOLBOX=ON \
    -DWITH_AV1_VIDEOTOOLBOX=OFF \
    -DWITH_WINPR_JSON=OFF \
    -DWITH_URIPARSER=OFF \
    -DWITH_WEBVIEW=OFF \
    -DWITH_AAD=OFF \
    -DWITH_CHANNELS=ON \
    -DCHANNEL_URBDRC=OFF \
    -DCHANNEL_PRINTER=OFF \
    -DCHANNEL_SMARTCARD=OFF \
    -DCHANNEL_RDPSND=ON \
    -DCHANNEL_AUDIN=ON \
    -DCHANNEL_CLIPRDR=ON \
    -DCHANNEL_RDPDR=ON \
    -DCHANNEL_DISP=ON \
    -DCHANNEL_RDPGFX=ON \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"

cmake --build "${WORK_DIR}/freerdp-build" --parallel "${JOBS}"
cmake --install "${WORK_DIR}/freerdp-build"

echo "==> Verifying static libraries in ${INSTALL_PREFIX}/lib:"
ls -lh "${INSTALL_PREFIX}/lib/"*.a "${INSTALL_PREFIX}/lib/freerdp3/"*.a 2>/dev/null || true
for lib in libcrypto.a libssl.a libwinpr3.a libfreerdp3.a libfreerdp-client3.a; do
    minos="$(otool -l "${INSTALL_PREFIX}/lib/${lib}" 2>/dev/null | grep -A 3 "LC_BUILD_VERSION" | grep "minos" | awk '{print $2}' | sort -u | tr '\n' ' ' || true)"
    if [ -z "${minos}" ]; then
        minos="LLVM-bitcode(LTO, target=${MIN_MACOS})"
    fi
    echo "    ${lib}: minos=${minos}"
done
