# velox-mpv-builds

Reproducible build recipes for the trimmed, LGPL-only `libmpv` shipped in
[Velox](https://github.com/velox-media-studio). This repository is licensed
under MPL-2.0 (`LICENSE`); the bundled dependencies are listed in
`THIRD_PARTY.md` and `sources.lock`.

## Artifacts

- `Libmpv.xcframework`: iOS (arm64), iOS Simulator (arm64), macOS (arm64).
- `libmpv-android`: `arm64-v8a`, `armeabi-v7a`, `x86_64`.

## Build

```sh
scripts/fetch-sources.sh --platform all        # or apple / android
# Apple/Android build scripts then configure and build from build/src/<name>
scripts/check-license.sh \
  --ffmpeg-build <ffmpeg-build-dir> \
  --mpv-build <mpv-build-dir> \
  --lib <path-to-final-dynamic-library>
```

### Android

`scripts/build-android.sh --abi ABI` builds one of `arm64-v8a`, `armeabi-v7a`
or `x86_64` with the NDK version and minimum API from `versions.env`. It
requires `ANDROID_NDK_HOME` (or `ANDROID_HOME/ndk/<version>`) and a Linux
host. The script runs the license and component gates, checks exported symbols
and SONAME, verifies that only NDK system libraries are needed, checks 16 KB
LOAD alignment for 64-bit ABIs, rejects TEXTREL, and rejects embedded build
paths before staging the result under `dist/android/<abi>`.

`scripts/package-android.sh --input <staged-dir> --out dist` combines the three
ABI stages into:

- `dist/libmpv-android.zip`: `jniLibs/<abi>/libmpv.so` (stripped),
  `include/mpv/*.h`, `fonts.conf`, `VERSION.txt` and license texts.
- `dist/libmpv-android-symbols.zip`: the matching unstripped libraries for
  crash symbolication; each stripped/unstripped pair has the same GNU build ID.

The shared library exports only `mpv_*` functions plus
`av_jni_set_java_vm` (controlled by `config/libmpv-android.map`). The JNI hook
is required because mpv obtains the Java VM through FFmpeg; the app must call
`av_jni_set_java_vm` after loading `libmpv.so` and before using AudioTrack or
MediaCodec.

Fontconfig uses Android's system fonts. Before loading `libmpv.so`, set
`FONTCONFIG_FILE` to the packaged `fonts.conf` and `XDG_CACHE_HOME` to a
writable cache directory:

```sh
FONTCONFIG_FILE=/path/to/fonts.conf XDG_CACHE_HOME=/path/to/cache
```

`fonts.conf` reads `/system/fonts` and `/product/fonts`; fontconfig resolves
its `prefix="xdg"` cache entry through `XDG_CACHE_HOME`. Do not rely on mpv
finding its own configuration: libmpv defaults to `config=no`, so it will not
look for an mpv config file on its own.

The emulator smoke tests compare `screenshot-raw video` and
`screenshot-raw subtitles` for a Chinese SRT rendered with the system fonts;
`scripts/test-android-emulator.sh` runs `tests/smoke/decode.c` and
`tests/smoke/subtitles.c` on an API 26 image and on a 16 KB page-size image.

Toolchain and target versions live in `versions.env`. Dependency versions and
hashes live only in `sources.lock`. Local CI checks:

```sh
scripts/check-sources-lock.sh
scripts/gen-third-party.sh --check
scripts/fetch-sources.sh --verify-only --platform all
tests/check-license.sh
tests/ffmpeg-components.sh
```

## Upgrading dependencies

1. Update the entry in `sources.lock` (name, version, type, URL, SHA256 or git
   commit, SPDX license, platform). For git, update the pinned commit only.
2. If `mpv` changes, update `MPV_VERSION` in `versions.env` to match.
3. For tarballs, verify the upstream checksum/signature where published and
   compute the SHA256.
4. For glslang, keep the SPDX expression faithful to its `LICENSE.txt`.
5. Regenerate and check the license table, then run the verification commands
   above:
   `scripts/gen-third-party.sh && scripts/gen-third-party.sh --check`.

## Replacing the LGPL libraries

The final `libmpv` dynamic library (and its bundled LGPL dependencies) can be
replaced inside the Velox app bundle/framework by rebuilding it from the
matching `sources.lock` entries and swapping the dynamic library file(s). The
app does not need to be rebuilt. On iOS and macOS, re-sign the app/framework
after replacing the dynamic libraries. Keep `LICENSE` and `THIRD_PARTY.md` with
the redistributed binaries.

## Interfaces for build scripts

- Environment: `VELOX_BUILD_DIR` overrides the working directory
  (default: `build/`). Layout: `build/src/<name>` for extracted sources,
  `build/tmp/` for temporary files. A successful fetch writes
  `build/src/<name>/.velox-source`; matching version/type/revision marks it as
  up to date and skips it on the next non-verify fetch.
- `scripts/lib/common.sh`: logging (`log_info`, `log_warn`, `log_error`, `die`),
  `require_cmd`, `require_free_space`, `sha256_file`, `load_versions`,
  `validate_sources_lock`, `lock_entries`, `sources_for_platform`,
  `config_section_lines`.
- `scripts/lib/ffmpeg.sh`: `ffmpeg_component_flags <apple|android|all>`,
  `ffmpeg_flag_args <apple|android|all>`, `ffmpeg_configure_args <platform>`,
  `ffmpeg_check_configure_output <logfile|stdin>` (only catches a whole-list
  `did not match anything`; use `ffmpeg_verify_components` for per-component
  checks), `ffmpeg_verify_components <build-dir> <apple|android|all>`.
- `config/ffmpeg-components.txt` and `config/ffmpeg-flags.txt`: sections
  `[common]`, `[apple]`, `[android]`; `config/mpv-options.txt`: `key=value`
  meson options per section.
- `scripts/check-license.sh`: accepts repeated `--lib`, optional
  `--ffmpeg-build`, `--mpv-build`, `--sources-lock`; omitted inputs are
  reported as skipped, while provided paths that do not exist fail.
