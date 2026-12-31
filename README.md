# velox-mpv-builds

Build recipes for the trimmed, LGPL-only `libmpv` used by
[Velox](https://github.com/velox-media-studio/velox-app). The Velox app itself
is in its own repository.

This repository is licensed under MPL-2.0 (`LICENSE`). The libmpv binaries are
LGPL-2.1-or-later. The other bundled components have their own licenses; they
are listed in `THIRD_PARTY.md` and pinned in `sources.lock`.

## Downloads

Prebuilt files are on the [Releases](https://github.com/velox-media-studio/velox-mpv-builds/releases)
page. Each release is a pre-release. Tags look like `v<mpv version>-velox.<build revision>`,
for example `v0.42.0-velox.1` (mpv 0.42.0).

| File | What it is | Platform | Minimum OS |
| --- | --- | --- | --- |
| `Libmpv.xcframework.zip` | libmpv for macOS arm64, iOS device arm64 and iOS Simulator arm64 | macOS, iOS | macOS 13.0, iOS 16.0 |
| `MoltenVK.xcframework.zip` | MoltenVK (Vulkan on Metal), cropped to the same three arm64 slices from the official MoltenVK 1.4.2 release | macOS, iOS | same as above |
| `dSYMs.zip` | Debug symbols for the Apple slices | macOS, iOS | — |
| `libmpv-android.zip` | `jniLibs/<abi>/libmpv.so` (stripped) for `arm64-v8a`, `armeabi-v7a` and `x86_64`; `include/mpv/*.h`; `fonts.conf`; `VERSION.txt`; license texts | Android | API 26 |
| `libmpv-android-symbols.zip` | Unstripped `libmpv.so` for the same ABIs, with the same GNU build IDs as the stripped ones, for crash symbolication | Android | API 26 |
| `velox-mpv-sources-<version>.tar.zst` | Corresponding source: every locked dependency archive (or git tree), the patches, config, scripts, license and lock files | Any | — |
| `SHA256SUMS` | SHA-256 checksums of the six files above | — | — |

Both Apple libraries are stripped of debug and local symbols; exported symbols
are unchanged. Symbols for `Libmpv` are in `dSYMs.zip`. The official MoltenVK
release has no dSYM, so `dSYMs.zip` has none for it. To read MoltenVK frames in
a crash report, look up the addresses in the `MoltenVK` binary from the official
release of the same version (same UUID, local symbols included).

Check the downloads against `SHA256SUMS`, run in the folder that holds them:

```sh
shasum -a 256 -c SHA256SUMS   # macOS
sha256sum -c SHA256SUMS       # Linux
```

If the release has build provenance attestations, you can also verify one file
with the GitHub CLI:

```sh
gh attestation verify Libmpv.xcframework.zip --repo velox-media-studio/velox-mpv-builds
```

## Build it yourself

Each build needs its sources first. The build scripts stop with a message if
the source tree is missing.

### Apple

Needs an Apple Silicon Mac with Xcode. `build-apple.sh` refuses to run on any
other machine type.

```sh
scripts/fetch-sources.sh --platform apple
scripts/build-apple.sh --slice macos-arm64   # or ios-arm64, ios-arm64-simulator
```

Tools the script checks for: `awk cp df find grep head lipo ln mkdir nm otool sed strings tail xcrun codesign install_name_tool meson cmake make patch pkg-config python3`.
CI installs `meson`, `ninja`, `pkg-config` and `cmake` with Homebrew on its
`macos-26` runner.

Minimum OS versions come from `versions.env` (`MACOS_MIN_VERSION`,
`IOS_MIN_VERSION`).

The mpv source is upstream mpv at the commit pinned in `sources.lock`, plus
patches from `config/patches/`, applied by the build scripts in this order:
`mpv-moltenvk-context.patch` (Apple and Android) and `mpv-no-subprocess.patch`
(Apple only).

Apple builds use MoltenVK (`gpu-context=moltenvk` with a `CAMetalLayer`),
VideoToolbox hardware decode and the LGPL configuration. The iOS build uses
`audiounit` for audio. It turns off AppKit (`cocoa`), the CoreAudio HAL,
AVFoundation audio, the `fork`/`exec` subprocess feature (the mpv build option
removes the subprocess code entirely rather than using a stub) and the `libproc`
process APIs, which are unavailable or forbidden on iOS. Each slice stages
`Libmpv.framework`, `MoltenVK.framework` (cropped to the arm64 slice from the
official `MoltenVK-all.tar`) and a separate `dSYMs/Libmpv.framework.dSYM`. Both
libraries are stripped with `strip -S -x` before signing. The script verifies
that no local symbols remain and that stripping changed no export, plus exported
symbols, dynamic dependencies, architecture, platform/LoadCommand minimum OS,
forbidden iOS imports, build-machine paths and the LGPL license gate. The iOS
device slice is verified statically only.

After all three slices are built into `dist/<slice>`, package them:

```sh
scripts/package-apple.sh --input dist --out dist
```

The packager requires every framework to pass `codesign --verify --strict` and
the macOS frameworks to keep their symlinks, both in the input and again in the
unpacked zips. Copy slices between machines as tar archives, which keep the
symlinks.

This merges the slices into:

- `Libmpv.xcframework.zip`: macOS arm64, iOS device arm64 and iOS Simulator
  arm64 slices.
- `MoltenVK.xcframework.zip`: the same three arm64 slices cropped from the
  official precompiled MoltenVK release.
- `dSYMs.zip`: per-slice `Libmpv.framework.dSYM` bundles whose UUIDs are checked
  against the shipped binaries.
- `SHA256SUMS`: SHA-256 checksums of the three zips.

Packaging uses fixed timestamps, sorted entries, normalized permissions and
preserved symlinks, so re-running the packager on identical slice inputs
produces identical zip checksums. The prebuilt MoltenVK slice Info.plists still
report their upstream minimum OS (15.0), which is compatible with the iOS 16.0
target of `libmpv`.

`tests/formats/run.sh --framework-dir dist/macos-arm64` makes one short sample
of each supported format with the host `ffmpeg` (which needs libx264, libx265
and libmp3lame), then opens, seeks and plays every one with libmpv. It draws
into an offscreen layer and writes the sound to a file, and it fails on a wrong
duration, a flat picture, silence or a logged error. Formats that `ffmpeg` cannot
write (Indeo, Sorenson 3 and QDesign among them) have no sample. Set `KEEP_DIR`
to keep the samples, the result table and a thumbnail of each. It draws
with `vo=gpu-next` and VideoToolbox like the player. CI sets `FORMAT_VO=null`,
which checks the decoded frames without the GPU, because drawing them crashes
inside the virtual GPU driver of hosted runners.

`tests/apple/run-ios.sh --framework-dir dist/ios-arm64-simulator` compiles the
smoke test and render test as arm64 simulator executables and runs them with
`xcrun simctl spawn` on iOS 18.5 and 27.0. The render test checks the same
four-color and letterbox pixel patterns as macOS and writes
`quadrants.png`/`portrait.png`. On the simulator it reads back the actually
presented `CAMetalLayer` drawable because MoltenVK's host-visible buffer path
(`newBufferWithBytesNoCopy`) aborts inside `MTLSimDevice` on current Xcode
simulators. CI does not run this script; run it by hand.

`tests/apple/ios-host/run.sh --xcframework-dir DIR` generates a temporary iOS
host Xcode project (no `.xcodeproj` is committed), embeds both xcframeworks,
plays a generated 3-second H.264-free PNG/PCM QuickTime clip with a subtitle
over `audiounit` and MoltenVK, verifies EOF and subtitle/audio/frame state, and
saves a frame screenshot. Its project file is generated by
`tests/apple/ios-host/gen_xcodeproj.py`; test clips are generated by
`tests/apple/ios-host/gen_clip.py`. CI does not run this either.

### Android

Needs a Linux host. `build-android.sh` refuses to run on any other OS. The
NDK comes from `ANDROID_NDK_HOME`, or from `ANDROID_HOME/ndk/<version>`, where
`<version>` is `ANDROID_NDK_VERSION` in `versions.env`.

```sh
scripts/fetch-sources.sh --platform android
scripts/build-android.sh --abi arm64-v8a     # or armeabi-v7a, x86_64
```

Tools the script checks for: `awk cmake df find grep head make meson patchelf pkg-config python3 sed strings tee wc`.
CI on Ubuntu 24.04 also installs `ninja-build`, `gperf`, `nasm`, `zip` and
`unzip`, and installs `meson>=1.11.0` with pip. The script does not check the
meson version.

Minimum API comes from `ANDROID_MIN_API` in `versions.env`. The script uses the
NDK version and minimum API from `versions.env`. It runs the license and
component gates, checks exported symbols and SONAME, verifies that only NDK
system libraries are needed, checks 16 KB LOAD alignment for 64-bit ABIs,
rejects TEXTREL, and rejects embedded build paths before staging the result
under `dist/android/<abi>`.

After all three ABIs are built, package them:

```sh
scripts/package-android.sh --input dist/android --out dist
```

This creates `dist/libmpv-android.zip` and `dist/libmpv-android-symbols.zip`.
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

### Disk space

Both build scripts stop when less than 2 GB is free in the build directory
(`VELOX_MIN_FREE_KB`, default 2097152 KiB). The scripts do not state a total
size requirement.

### Versions

Toolchain and target versions live in `versions.env`. Dependency versions and
hashes live only in `sources.lock`.

## Checks

### Local checks

Run these before opening a pull request. They are the same checks CI runs:

```sh
shellcheck scripts/*.sh scripts/lib/*.sh tests/*.sh
scripts/check-sources-lock.sh
scripts/gen-third-party.sh --check
scripts/fetch-sources.sh --verify-only --platform all
tests/check-license.sh
tests/ffmpeg-components.sh
```

`fetch-sources.sh --verify-only` downloads each source archive, checks it, and
deletes it, so it needs network access.

### Workflows

The workflows are in `.github/workflows/`:

- `lint.yml`: runs on pushes to `main`, on pull requests, and when `release.yml`
  calls it. It runs shellcheck on `scripts/`, `scripts/lib/` and `tests/*.sh`,
  checks `sources.lock` and `versions.env`, checks that `THIRD_PARTY.md` is
  current, verifies every source download, and runs the license and FFmpeg
  component test cases.
- `apple.yml`: runs on pull requests that touch `scripts/`, `config/`, `tests/`,
  `sources.lock` or `versions.env`, on pushes to `main`, on manual dispatch, and
  when `release.yml` calls it. It builds the three Apple slices on `macos-26`.
  The macOS slice also runs `tests/smoke/run.sh`, `tests/apple/run.sh` and
  `tests/formats/run.sh`. Each slice job uploads its output as `libmpv-<slice>.tar.gz`; the package job
  unpacks the three tarballs and packages the xcframeworks.
- `android.yml`: same triggers as `apple.yml`. It builds the three ABIs on
  Ubuntu 24.04 and packages the two zips. Then it runs
  `scripts/test-android-emulator.sh` on an API 26 image and on an API 35 image
  with 16 KB pages.
- `release.yml`: runs on `v*` tags and on manual dispatch. It checks that the
  tag equals `v<MPV_VERSION>-velox.<BUILD_REVISION>` from `versions.env` and that
  `MPV_VERSION` matches the mpv entry in `sources.lock`. It then runs the apple,
  android and lint workflows, and publishes the pre-release with the files listed
  under [Downloads](#downloads).

## Supported formats, codecs and protocols

The exact lists are in `config/ffmpeg-components.txt` (the FFmpeg allow-list:
`[common]`, plus `[apple]` and `[android]` sections) and
`config/ffmpeg-flags.txt`. Anything not in those files is not in the build.

- **Protocols:** `file`, `http` and `tcp`. No TLS library is enabled, so
  `https://` is not in the list.
- **Containers and demuxers:** MP4/MOV, Matroska, AVI, MXF, raw DV, MPEG-TS and
  program streams, HLS, FLV, RealMedia, ASF, Ogg, WAV, AIFF, CAF, IVF, and the
  audio formats MP3, AAC, FLAC, APE, WavPack, TAK, TTA, AC-3/E-AC-3, DTS,
  TrueHD/MLP.
- **Video decoders:** H.264, HEVC, VVC, AV1 (dav1d), VP8, VP9, MPEG-1/2/4
  (including the older Microsoft MPEG-4 variants), H.263, VC-1, WMV, RealVideo,
  Theora, MJPEG, PNG, ProRes and FFV1. Hardware decode uses VideoToolbox on
  Apple and MediaCodec on Android.
  - Professional and intermediate: DNxHD/DNxHR, CineForm, DV, Apple
    Intermediate Codec, JPEG 2000, TIFF, MJPEG-B, uncompressed video (including
    v210 and r210).
  - Lossless: HuffYUV, FFVHuff, Ut Video, MagicYUV, Lagarith.
  - Older and screen capture: Cinepak, Indeo 2 to 5, Microsoft Video 1 and RLE,
    QuickTime Animation, RPZA and Graphics, Sorenson 1 and 3, 8BPS, H.261, ZMBV,
    CamStudio, TechSmith 1 and 2, Fraps.
- **Audio decoders:** AAC, AC-3/E-AC-3, TrueHD/MLP, DTS, FLAC, ALAC, MP1/2/3,
  Opus, Vorbis, WMA (including Voice), APE, WavPack, TAK, AMR-NB/WB, PCM, ADPCM
  (Microsoft, IMA, QuickTime, Yamaha, Flash), MACE, QDesign, QCELP, GSM,
  TrueSpeech, IMC, IAC, Nellymoser and Speex.
- **Subtitles:** ASS/SSA, SRT, WebVTT, PGS, DVD, DVB, XSUB, CEA-608, MicroDVD,
  SAMI, SubViewer, MPL2 and plain text.
- **Encoders:** none. **Muxers:** S/PDIF only.

mpv's own options are in `config/mpv-options.txt`.

## Upgrading dependencies

1. Update the entry in `sources.lock` (name, version, type, URL, SHA256 or git
   commit, SPDX license, platform). For git, update the pinned commit only.
2. If `mpv` changes, update `MPV_VERSION` in `versions.env` to match.
3. For tarballs, verify the upstream checksum/signature where published and
   compute the SHA256.
4. For glslang, keep the SPDX expression faithful to its `LICENSE.txt`.
5. Regenerate and check the license table, then run the local checks above:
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
  meson options per section (`[common]`, `[apple]`, `[apple-macos]`,
  `[apple-ios]`, `[android]`).
- `scripts/check-license.sh`: accepts repeated `--lib`, optional
  `--ffmpeg-build`, `--mpv-build`, `--sources-lock`; omitted inputs are
  reported as skipped, while provided paths that do not exist fail.
