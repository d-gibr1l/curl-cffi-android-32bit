# curl-cffi-android-32bit

Prebuilt **32-bit Android (`armeabi-v7a`)** Python wheels for [`curl_cffi`](https://github.com/lexiforest/curl_cffi) and its companion [`cffi`](https://cffi.readthedocs.io/) backend, plus the automated NDK cross-compile script and GitHub Actions workflow that build them.

## Why this exists

Upstream `curl_cffi` publishes Android wheels for `arm64-v8a`, leaving 32-bit-only Android phones (`armeabi-v7a`, common on budget devices like Samsung Galaxy A0x Core) without browser TLS/HTTP2 impersonation for tools like `yt-dlp --impersonate`, `gallery-dl`, or `Instaloader`.

Meanwhile, upstream [`lexiforest/curl-impersonate`](https://github.com/lexiforest/curl-impersonate) *does* publish prebuilt `armv7-linux-android` static libraries. This repo bridges that gap by cross-compiling the `cffi` and `curl_cffi` Python extensions against those official archives with the Android NDK.

## Key details

- **Target ABI:** `armeabi-v7a` (32-bit ARMv7-A, softfp, Thumb-2)
- **Minimum Android version:** API 24 (Android 7.0+)
- **Python compatibility:** CPython 3.14 (Termux / `ytdlnis-packages`-compatible Android runtimes linking `libpython3.14.so` and `libffi.so`)
- **Zero extra C++ runtime needed:** `libc++` is statically linked (`-static-libstdc++` + `-Wl,--exclude-libs,ALL`), so `_wrapper.abi3.so` does **not** need a bundled `libc++_shared.so` (saving ~2 MB unpacked) and hides BoringSSL symbols to avoid collisions with Android's system TLS stack.
- **Verified at build time:** Every build checks ELF32/ARM headers, zero `DT_TEXTREL`, non-executable `GNU_STACK`, `PyInit_*` exports, and resolves every imported symbol against the Android API 24 NDK sysroot + `libpython3.14.so` + `libffi.so`.

## Using the wheels

Download the `.whl` files from the [Releases](../../releases) page:

- `curl_cffi-<ver>-cp314-cp314-android_24_armeabi_v7a.whl`
- `cffi-<ver>-cp314-cp314-android_24_armeabi_v7a.whl`

### In Termux (32-bit ARM)

```bash
pkg install python libffi
pip install certifi
pip install ./cffi-*.whl ./curl_cffi-*.whl
```

### In an Android app bundling Python (e.g., ComfortDL, YTDLnis-based runtimes)

Unzip both `.whl` files directly into your `armeabi-v7a` runtime's `usr/lib/python3.14/site-packages/` directory (ensure `certifi` and `usr/lib/libffi.so` are present in the runtime).

## Building locally

On Linux or Ubuntu WSL2 with Android NDK installed (NDK r26+ / r28c tested) and Python 3:

```bash
NDK=/path/to/android-ndk bash build.sh
```

Built wheels and `SHA256SUMS.txt` are written to `dist/`. You can override versions via environment variables:

```bash
CURL_CFFI_VER=0.17.1 CURL_IMPERSONATE_VER=2.4.2 CFFI_VER=2.0.0 API=24 bash build.sh
```

## Triggering a new release on GitHub

1. Update the default versions in `build.sh` and `.github/workflows/build.yml` (or run the workflow manually via **Actions → Build 32-bit Android curl_cffi wheels → Run workflow**).
2. Push a version tag such as `v0.17.1` to automatically build, verify, and publish the wheels to GitHub Releases.

## Credits & Licenses

- Build scripts in this repository are MIT licensed (see [LICENSE](LICENSE)).
- Upstream [`curl_cffi`](https://github.com/lexiforest/curl_cffi) (MIT), [`curl-impersonate`](https://github.com/lexiforest/curl-impersonate) (MIT + bundled BoringSSL, curl, nghttp2, nghttp3, ngtcp2, brotli, zlib, zstd licenses), and [`cffi`](https://github.com/python-cffi/cffi) (MIT) license files are bundled inside each wheel's `.dist-info/licenses/` directory.
