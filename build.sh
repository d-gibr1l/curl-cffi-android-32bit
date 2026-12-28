#!/usr/bin/env bash
# Cross-compiles standard Python .whl wheels for cffi and curl_cffi targeting
# 32-bit Android (armeabi-v7a, API 24+, CPython 3.14 / Termux-compatible runtimes).
#
# - Uses upstream lexiforest/curl-impersonate's prebuilt static libcurl-impersonate.a
#   (BoringSSL, nghttp2, nghttp3, ngtcp2, brotli, zlib, zstd, patched libcurl).
# - Statically links libc++ (NDK libc++_static.a + libc++abi.a) with symbol hiding
#   (-Wl,--exclude-libs,ALL), so no external libc++_shared.so is needed at runtime.
# - Pulls ABI-matched Python 3.14 + libffi headers and link stubs from Termux's
#   binary-arm repository.
# - Verifies ELF architecture, NEEDED libraries, zero TEXTREL, non-executable stack,
#   PyInit exports, and every undefined symbol against Android API 24 sysroot.
#
# Usage:
#   bash build.sh
#
# Optional environment overrides:
#   NDK=/path/to/android-ndk
#   API=24
#   CFFI_VER=2.0.0
#   CURL_CFFI_VER=0.17.1
#   CURL_IMPERSONATE_VER=2.4.2
#   OUT_DIR=./dist
set -euo pipefail

API="${API:-24}"
CFFI_VER="${CFFI_VER:-2.0.0}"
CURL_CFFI_VER="${CURL_CFFI_VER:-0.17.1}"
CURL_IMPERSONATE_VER="${CURL_IMPERSONATE_VER:-2.4.2}"

ABI="armeabi-v7a"
WHEEL_PLAT="android_${API}_armeabi_v7a"
TRIPLE="armv7a-linux-androideabi"
SYSROOT_TRIPLE="arm-linux-androideabi"
CURL_ARCH="armv7"
TERMUX_ARCH="arm"
ARCH_CFLAGS="-march=armv7-a -mfloat-abi=softfp -mfpu=vfpv3-d16 -mthumb"

# Auto-detect Android NDK (works on GitHub Actions ubuntu-latest and local Linux/WSL2).
if [ -z "${NDK:-}" ]; then
  for candidate in \
    "${ANDROID_NDK_LATEST_HOME:-}" \
    "${ANDROID_NDK_HOME:-}" \
    "${ANDROID_NDK_ROOT:-}" \
    "/tmp/ndk-linux/android-ndk-r28c"; do
    if [ -n "$candidate" ] && [ -d "$candidate/toolchains/llvm/prebuilt/linux-x86_64" ]; then
      NDK="$candidate"
      break
    fi
  done
fi

TOOLCHAIN="${NDK:-}/toolchains/llvm/prebuilt/linux-x86_64"
[ -d "$TOOLCHAIN" ] || { echo "Android NDK not found. Set NDK=/path/to/android-ndk." >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/dist}"
WORK="${WORK_DIR:-${TMPDIR:-/tmp}/curl-cffi-android-32bit-build}"
DL="$WORK/dl"
BUILD="$WORK/work"
TERMUX_DIR="$WORK/termux-$TERMUX_ARCH"

mkdir -p "$DL" "$OUT_DIR"

echo "Using NDK: $NDK"
echo "Building cffi==$CFFI_VER + curl_cffi==$CURL_CFFI_VER (libcurl-impersonate==$CURL_IMPERSONATE_VER) for $ABI (API $API)"

# 1. Host venv with cffi==$CFFI_VER (needed to run ffibuilder.emit_c_code()).
VENV="$WORK/venv"
if [ ! -x "$VENV/bin/python" ] || ! "$VENV/bin/python" -c "import cffi; assert cffi.__version__ == '$CFFI_VER'" 2>/dev/null; then
  echo "Setting up host Python venv with cffi==$CFFI_VER..."
  rm -rf "$VENV"
  python3 -m venv "$VENV"
  "$VENV/bin/pip" install --quiet --upgrade pip
  "$VENV/bin/pip" install --quiet "cffi==$CFFI_VER"
fi

# 2. Download source tarballs and prebuilt libcurl-impersonate archive.
CFFI_TAR="$DL/cffi-$CFFI_VER.tar.gz"
if [ ! -f "$CFFI_TAR" ]; then
  echo "Downloading cffi $CFFI_VER..."
  CFFI_URL="$(python3 -c "
import json, urllib.request
d = json.loads(urllib.request.urlopen('https://pypi.org/pypi/cffi/$CFFI_VER/json').read())
for u in d['urls']:
    if u['packagetype'] == 'sdist':
        print(u['url']); break
")"
  curl -fsSL --retry 5 -o "$CFFI_TAR" "$CFFI_URL"
fi

CURL_CFFI_TAR="$DL/curl_cffi-v$CURL_CFFI_VER.tar.gz"
if [ ! -f "$CURL_CFFI_TAR" ]; then
  echo "Downloading curl_cffi v$CURL_CFFI_VER..."
  curl -fsSL --retry 5 -o "$CURL_CFFI_TAR" \
    "https://github.com/lexiforest/curl_cffi/archive/refs/tags/v$CURL_CFFI_VER.tar.gz"
fi

LIBCURL_TAR="$DL/libcurl-impersonate-v$CURL_IMPERSONATE_VER.$CURL_ARCH-linux-android.tar.gz"
if [ ! -f "$LIBCURL_TAR" ]; then
  echo "Downloading libcurl-impersonate v$CURL_IMPERSONATE_VER ($CURL_ARCH-linux-android)..."
  curl -fsSL --retry 5 -o "$LIBCURL_TAR" \
    "https://github.com/lexiforest/curl-impersonate/releases/download/v$CURL_IMPERSONATE_VER/libcurl-impersonate-v$CURL_IMPERSONATE_VER.$CURL_ARCH-linux-android.tar.gz"
fi

# 3. Fetch Termux arm python + libffi packages for exact headers and link libraries.
if [ ! -d "$TERMUX_DIR/include/python"* ] || [ ! -f "$TERMUX_DIR/include/ffi.h" ] || [ ! -f "$TERMUX_DIR/lib/libffi.so" ]; then
  echo "Fetching Termux ($TERMUX_ARCH) python + libffi packages..."
  rm -rf "$TERMUX_DIR" && mkdir -p "$TERMUX_DIR/tmp"
  PKG_LIST="$DL/termux-$TERMUX_ARCH-Packages"
  if [ ! -f "$PKG_LIST" ]; then
    curl -fsSL --retry 5 -o "$PKG_LIST" \
      "https://packages.termux.dev/apt/termux-main/dists/stable/main/binary-$TERMUX_ARCH/Packages"
  fi
  PKGS="$(python3 - "$PKG_LIST" << 'PY'
import sys
cur, found = {}, {}
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            pkg = cur.get("Package")
            if pkg in ("python", "libffi"):
                found[pkg] = cur.get("Filename", "")
            cur = {}
        elif ": " in line:
            k, v = line.split(": ", 1)
            cur[k] = v
for k in ("python", "libffi"):
    if not found.get(k):
        raise SystemExit(f"Missing {k} in Termux Packages index")
    print(f"{k} {found[k]}")
PY
)"
  while read -r pkg rel; do
    deb="$DL/$(basename "$rel")"
    if [ ! -f "$deb" ]; then
      curl -fsSL --retry 5 -o "$deb" "https://packages.termux.dev/apt/termux-main/$rel"
    fi
    rm -rf "$TERMUX_DIR/tmp/$pkg" && mkdir -p "$TERMUX_DIR/tmp/$pkg"
    (cd "$TERMUX_DIR/tmp/$pkg" && ar x "$deb" && tar xf data.tar.*)
    cp -a "$TERMUX_DIR/tmp/$pkg/data/data/com.termux/files/usr/include" "$TERMUX_DIR/"
    mkdir -p "$TERMUX_DIR/lib"
    cp -a "$TERMUX_DIR/tmp/$pkg/data/data/com.termux/files/usr/lib/"libpython*.so* "$TERMUX_DIR/lib/" 2>/dev/null || true
    cp -a "$TERMUX_DIR/tmp/$pkg/data/data/com.termux/files/usr/lib/"libffi*.so* "$TERMUX_DIR/lib/" 2>/dev/null || true
  done <<< "$PKGS"
  rm -rf "$TERMUX_DIR/tmp"
fi

PY_INC_DIR="$(echo "$TERMUX_DIR"/include/python3.*)"
PY_VER="$(basename "$PY_INC_DIR" | sed 's/^python//')"
PY_TAG="cp${PY_VER//./}"
SOABI="cpython-${PY_VER//./}-arm-linux-androideabi"
echo "Detected Termux Python ABI: Python $PY_VER ($SOABI)"

CC="$TOOLCHAIN/bin/${TRIPLE}${API}-clang"
CXX="$TOOLCHAIN/bin/${TRIPLE}${API}-clang++"
STRIP="$TOOLCHAIN/bin/llvm-strip"
READELF="$TOOLCHAIN/bin/llvm-readelf"
NM="$TOOLCHAIN/bin/llvm-nm"

rm -rf "$BUILD"
mkdir -p "$BUILD/libcurl" "$BUILD/src" "$BUILD/stage-cffi" "$BUILD/stage-curl"

tar xf "$LIBCURL_TAR" -C "$BUILD/libcurl"
tar xf "$CFFI_TAR" -C "$BUILD/src"
tar xf "$CURL_CFFI_TAR" -C "$BUILD/src"

CFFI_SRC="$BUILD/src/cffi-$CFFI_VER"
CURL_SRC="$BUILD/src/curl_cffi-$CURL_CFFI_VER"

# 4. Cross-compile cffi's _cffi_backend.<SOABI>.so
CFFI_SO="$BUILD/stage-cffi/_cffi_backend.$SOABI.so"
echo "Compiling _cffi_backend.$SOABI.so..."
"$CC" \
  $ARCH_CFLAGS -O2 -fPIC -shared \
  -DHAVE_SYS_UN_H=1 \
  -I"$PY_INC_DIR" \
  -I"$TERMUX_DIR/include" \
  -I"$CFFI_SRC/src/c" \
  "$CFFI_SRC/src/c/_cffi_backend.c" \
  -L"$TERMUX_DIR/lib" \
  "-lpython$PY_VER" -lffi -ldl -lm \
  -Wl,-z,max-page-size=16384 \
  -o "$CFFI_SO"
"$STRIP" --strip-unneeded "$CFFI_SO"

cp -a "$CFFI_SRC/src/cffi" "$BUILD/stage-cffi/cffi"
find "$BUILD/stage-cffi/cffi" -name "__pycache__" -exec rm -rf {} +

# 5. Generate curl_cffi/_wrapper.c and cross-compile curl_cffi/_wrapper.abi3.so
echo "Generating curl_cffi/_wrapper.c..."
"$VENV/bin/python" - "$CURL_SRC" "$BUILD/_wrapper.c" << 'PY'
import sys
from pathlib import Path
from cffi import FFI

root = Path(sys.argv[1])
ffi = FFI()
ffi.set_source("curl_cffi._wrapper", '#include "shim.h"')
ffi.cdef((root / "ffi/cdef.c").read_text(encoding="utf-8"))
ffi.emit_c_code(sys.argv[2])
PY

cp -a "$CURL_SRC/curl_cffi" "$BUILD/stage-curl/curl_cffi"
find "$BUILD/stage-curl/curl_cffi" -name "__pycache__" -exec rm -rf {} +

WRAPPER_SO="$BUILD/stage-curl/curl_cffi/_wrapper.abi3.so"
echo "Compiling curl_cffi/_wrapper.abi3.so..."
"$CC" \
  $ARCH_CFLAGS -O2 -fPIC -c \
  -DPy_LIMITED_API=0x030a0000 \
  -I"$PY_INC_DIR" \
  -I"$CURL_SRC/ffi" \
  -I"$BUILD/libcurl/include" \
  "$BUILD/_wrapper.c" \
  -o "$BUILD/_wrapper.o"

"$CC" \
  $ARCH_CFLAGS -O2 -fPIC -c \
  -I"$CURL_SRC/ffi" \
  -I"$BUILD/libcurl/include" \
  "$CURL_SRC/ffi/shim.c" \
  -o "$BUILD/shim.o"

"$CXX" \
  $ARCH_CFLAGS -O2 -fPIC -shared \
  -static-libstdc++ \
  "$BUILD/_wrapper.o" "$BUILD/shim.o" \
  -Wl,--whole-archive "$BUILD/libcurl/libcurl-impersonate.a" -Wl,--no-whole-archive \
  -Wl,--exclude-libs,ALL \
  -Wl,-z,max-page-size=16384 \
  -L"$TERMUX_DIR/lib" \
  "-lpython$PY_VER" -lm -ldl \
  -o "$WRAPPER_SO"
"$STRIP" --strip-unneeded "$WRAPPER_SO"

# 6. Verify ELF headers, NEEDED libs, zero TEXTREL, RW stack, exports & API-24 symbols.
echo "Verifying compiled 32-bit ARM binaries..."
python3 - "$READELF" "$NM" "$TOOLCHAIN/sysroot/usr/lib/$SYSROOT_TRIPLE/$API" \
  "$TERMUX_DIR/lib" "$PY_VER" "$CFFI_SO" "$WRAPPER_SO" << 'PY'
import os, subprocess, sys

readelf, nm, sysroot_api, rt_libs, py_ver, cffi_so, wrapper_so = sys.argv[1:]

def defined_dynsyms(path):
    out = subprocess.check_output([nm, "-D", "--defined-only", path], text=True)
    return {l.strip().split()[-1].split("@")[0] for l in out.splitlines() if len(l.strip().split()) >= 3}

def undefined_dynsyms(path):
    out = subprocess.check_output([nm, "-D", "-u", path], text=True)
    return {l.strip().split()[-1].split("@")[0] for l in out.splitlines() if len(l.strip().split()) >= 2 and l.strip().split()[-2] == "U"}

py_lib = f"libpython{py_ver}.so"
allowed_needed = {py_lib, "libffi.so", "libc.so", "libm.so", "libdl.so"}
available = set()
for p in (
    os.path.join(rt_libs, py_lib),
    os.path.join(rt_libs, "libffi.so"),
    os.path.join(sysroot_api, "libc.so"),
    os.path.join(sysroot_api, "libm.so"),
    os.path.join(sysroot_api, "libdl.so"),
):
    available |= defined_dynsyms(p)

for so, init_sym in ((cffi_so, "PyInit__cffi_backend"), (wrapper_so, "PyInit__wrapper")):
    hdr = subprocess.check_output([readelf, "-h", so], text=True)
    assert "ELF32" in hdr and "Machine:                           ARM" in hdr, f"{so}: wrong ELF header\n{hdr}"
    dyn = subprocess.check_output([readelf, "-d", so], text=True)
    assert "TEXTREL" not in dyn, f"{so}: contains forbidden DT_TEXTREL"
    phdr = subprocess.check_output([readelf, "-l", so], text=True)
    for line in phdr.splitlines():
        if "GNU_STACK" in line:
            assert "RWE" not in line, f"{so}: executable GNU_STACK"
    needed = [l.split("[", 1)[1].split("]", 1)[0] for l in dyn.splitlines() if "(NEEDED)" in l and "[" in l]
    extra = set(needed) - allowed_needed
    assert not extra, f"{so}: unexpected NEEDED libs: {extra}"
    exported = defined_dynsyms(so)
    assert init_sym in exported, f"{so}: missing export {init_sym}"
    undef = undefined_dynsyms(so)
    missing = sorted(undef - available)
    assert not missing, f"{so}: unresolved symbols at API 24: {missing[:30]}"
    print(f"  OK {os.path.basename(so)}: {os.path.getsize(so)/1048576:.2f} MB | NEEDED={needed} | {len(undef)} imports resolved")
PY

# 7. Package standard PEP 427 .whl wheels with RECORD hashes + upstream licenses.
echo "Packaging .whl wheels into $OUT_DIR..."
python3 - "$OUT_DIR" "$BUILD/stage-cffi" "$BUILD/stage-curl" "$CFFI_SRC" "$CURL_SRC" "$BUILD/libcurl" \
  "$CFFI_VER" "$CURL_CFFI_VER" "$CURL_IMPERSONATE_VER" "$PY_TAG" "$WHEEL_PLAT" << 'PY'
import base64, hashlib, os, shutil, sys, zipfile

(
    out_dir, stage_cffi, stage_curl, cffi_src, curl_src, libcurl_dir,
    cffi_ver, curl_ver, imp_ver, py_tag, plat
) = sys.argv[1:]

def build_wheel(stage_dir, dist_name, version, wheel_tag, metadata_text, top_level, license_files):
    dist_info = f"{dist_name}-{version}.dist-info"
    di_path = os.path.join(stage_dir, dist_info)
    lic_dir = os.path.join(di_path, "licenses")
    os.makedirs(lic_dir, exist_ok=True)

    with open(os.path.join(di_path, "METADATA"), "w", encoding="utf-8", newline="\n") as f:
        f.write(metadata_text)
    with open(os.path.join(di_path, "WHEEL"), "w", encoding="utf-8", newline="\n") as f:
        f.write(
            "Wheel-Version: 1.0\n"
            "Generator: curl-cffi-android-32bit\n"
            "Root-Is-Purelib: false\n"
            f"Tag: {wheel_tag}\n"
        )
    with open(os.path.join(di_path, "top_level.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(top_level) + "\n")

    for src in license_files:
        if os.path.isfile(src):
            shutil.copy2(src, os.path.join(lic_dir, os.path.basename(src)))

    whl_name = f"{dist_name}-{version}-{wheel_tag}.whl"
    whl_path = os.path.join(out_dir, whl_name)
    records = []
    with zipfile.ZipFile(whl_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for dirpath, dirnames, filenames in os.walk(stage_dir):
            dirnames.sort()
            filenames.sort()
            for fn in filenames:
                full = os.path.join(dirpath, fn)
                arc = os.path.relpath(full, stage_dir).replace(os.sep, "/")
                if arc == f"{dist_info}/RECORD":
                    continue
                data = open(full, "rb").read()
                info = zipfile.ZipInfo(arc, date_time=(2026, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                mode = 0o755 if fn.endswith(".so") else 0o644
                info.external_attr = (0o100000 | mode) << 16
                zf.writestr(info, data)
                digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")
                records.append(f"{arc},sha256={digest},{len(data)}")
        rec_arc = f"{dist_info}/RECORD"
        records.append(f"{rec_arc},,")
        rec_info = zipfile.ZipInfo(rec_arc, date_time=(2026, 1, 1, 0, 0, 0))
        rec_info.compress_type = zipfile.ZIP_DEFLATED
        rec_info.external_attr = (0o100000 | 0o644) << 16
        zf.writestr(rec_info, ("\n".join(records) + "\n").encode("utf-8"))
    print(f"  Built {whl_name} ({os.path.getsize(whl_path)/1048576:.2f} MB)")
    return whl_path

cffi_meta = (
    "Metadata-Version: 2.1\n"
    "Name: cffi\n"
    f"Version: {cffi_ver}\n"
    "Summary: Foreign Function Interface for Python calling C code.\n"
    "Home-page: https://cffi.readthedocs.io/\n"
    "License: MIT\n"
    "Requires-Dist: pycparser; platform_python_implementation != 'PyPy'\n"
)

curl_meta = (
    "Metadata-Version: 2.1\n"
    "Name: curl_cffi\n"
    f"Version: {curl_ver}\n"
    "Summary: libcurl ffi bindings for Python, with magic support for impersonating browsers.\n"
    "Home-page: https://github.com/lexiforest/curl_cffi\n"
    "License: MIT\n"
    f"Requires-Dist: cffi>={cffi_ver}\n"
    "Requires-Dist: certifi>=2024.2.2\n"
    "\n"
    f"32-bit Android (armeabi-v7a) build statically linked with libcurl-impersonate v{imp_ver} and NDK libc++.\n"
)

wheel_tag = f"{py_tag}-{py_tag}-{plat}"
cffi_whl = build_wheel(
    stage_cffi, "cffi", cffi_ver, wheel_tag, cffi_meta,
    ["_cffi_backend", "cffi"],
    [os.path.join(cffi_src, "LICENSE"), os.path.join(cffi_src, "AUTHORS")],
)
curl_lics = [os.path.join(curl_src, "LICENSE")] + [
    os.path.join(libcurl_dir, f) for f in sorted(os.listdir(libcurl_dir)) if f.startswith("LICENSE")
]
curl_whl = build_wheel(
    stage_curl, "curl_cffi", curl_ver, wheel_tag, curl_meta,
    ["curl_cffi"],
    curl_lics,
)

sums_path = os.path.join(out_dir, "SHA256SUMS.txt")
with open(sums_path, "w", encoding="utf-8", newline="\n") as f:
    for p in (curl_whl, cffi_whl):
        h = hashlib.sha256(open(p, "rb").read()).hexdigest()
        f.write(f"{h}  {os.path.basename(p)}\n")
print(f"  Wrote {os.path.basename(sums_path)}")
PY

echo "DONE"
