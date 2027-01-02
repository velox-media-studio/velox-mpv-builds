# velox-mpv-builds

Build recipes for the trimmed, LGPL-only `libmpv` used by
[Velox](https://github.com/velox-media-studio/velox-app). The Velox app itself
is in its own repository.

| Platform | Video output |
| --- | --- |
| Apple (macOS, iOS) | Vulkan on MoltenVK (`gpu-context=moltenvk`, the default) or native Metal (`gpu-context=metal`) |
| Android | Vulkan (`androidvk`), or OpenGL ES through EGL |
| Linux | Vulkan on Wayland (`waylandvk`) |
| Windows | Direct3D 11 |

```mermaid
flowchart TD
  src["sources.lock + config/patches"] --> build["scripts/build-*.sh<br/>(apple, android, linux, windows)"]
  build --> check["checks on the built library"]
  check --> pack["scripts/package-*.sh and runtime tests"]
  pack --> rel["GitHub Release"]
  rel --> lock["mpv.lock in the app repository"]
```

The app side is described in the
[architecture page](https://github.com/velox-media-studio/velox-app/blob/main/docs/architecture.html)
of the app repository.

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
| `libmpv-linux-<arch>.tar.gz` for `x86_64` and `aarch64` | `lib/libmpv.so.2`, headers, `lib/pkgconfig/mpv.pc`, `VERSION.txt`, license texts | Linux (Wayland) | Ubuntu 24.04, glibc 2.39 |
| `libmpv-linux-<arch>-symbols.tar.gz` | Debug symbols, linked to the library by `.gnu_debuglink` | Linux | — |
| `libmpv-windows-<arch>.zip` for `x86_64` and `arm64` | `bin/libmpv-2.dll`, `lib/mpv.lib` (MSVC), `lib/libmpv.dll.a` (MinGW), `lib/mpv.def`, headers, `lib/pkgconfig/mpv.pc`, `VERSION.txt`, license texts | Windows | Windows 10 |
| `libmpv-windows-<arch>-symbols.zip` | `libmpv-2.pdb` | Windows | — |
| `velox-mpv-sources-<version>.tar.zst` | Corresponding source: every locked dependency archive (or git tree), the patches, config, scripts, license and lock files | Any | — |
| `SHA256SUMS` | SHA-256 checksums of the files above | — | — |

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

The Android, Linux and Windows libraries and the source archive are built by GitHub
Actions and carry build provenance attestations, which you can verify with the
GitHub CLI:

```sh
gh attestation verify libmpv-android.zip --repo velox-media-studio/velox-mpv-builds
```

The Apple libraries are built from the tagged commit on the maintainer's Mac
with `scripts/release-apple.sh`, not by GitHub Actions, so they have no
attestation. Their SHA-256 values are in `SHA256SUMS` and in the release notes.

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
CI does not build the Apple libraries; see [Releasing](#releasing).

Minimum OS versions come from `versions.env` (`MACOS_MIN_VERSION`,
`IOS_MIN_VERSION`).

Sources are the ones pinned in `sources.lock`, plus the patches in
`config/patches/`, applied by the build scripts. mpv patches, in the order each
script applies them:

| Patch | Apple | Android | Linux | Windows | What it does |
| --- | --- | --- | --- | --- | --- |
| `mpv-moltenvk-context` | 1 | 1 | | | `moltenvk` GPU context |
| `mpv-vulkan-dynamic-1.1` | 2 | 2 | | | Looks up Vulkan 1.1 and Android surface functions at run time |
| `mpv-android-vulkan-zerocopy` | | 3 | | | Zero-copy hardware frames in Vulkan, surface resize |
| `mpv-ass-full-picture-when-cropped` | 3 | 4 | 1 | 1 | ASS/SSA layout under `video-crop` (below) |
| `mpv-no-subprocess` | 4 | | | | Lets the subprocess code be left out |
| `mpv-utils-mac-without-cocoa` | 5 | | | | Keeps macOS audio device names working without `cocoa` |
| `mpv-metal-context` | 6 | | | | `metal` GPU context |
| `mpv-vt-metal-device` | 7 | | | | VideoToolbox textures on the Metal device in use |
| `mpv-no-fstatfs-on-ios` | 8 | | | | No `fstatfs` on iOS (privacy rules) |
| `mpv-wayland-1.22` | | | 2 | | Builds against Wayland 1.22 |
| `mpv-hwdec-map-fallback` | 9 | 5 | | | Takes the next `--hwdec` method when frames cannot be mapped |

`mpv-ass-full-picture-when-cropped.patch` changes how ASS/SSA subtitles are laid
out under `video-crop`: they are placed and scaled against the picture before the
crop, so `\pos`, `\move`, `\clip` and drawings stay on the picture. Dialogue
without a position stays inside the window, or goes to its edges when the
`use-margins` options ask for that. A player must not compensate the crop with
`sub-scale` for ASS/SSA tracks. Converted text subtitles such as SRT, bitmap
subtitles and uncropped video render as before.

Patches to the other libraries:

| Patch | Platforms | What it does |
| --- | --- | --- |
| `ffmpeg-01-videotoolbox-async-metal` | Apple | Asynchronous VideoToolbox decoding (waits at most two seconds for a frame, half a second when draining after a time-out), Metal-compatible IOSurfaces, and above 4K60 a session that favours speed over power efficiency |
| `freetype-01` to `freetype-09` (`-hvf-*`) | Apple | Upstream fixes to FreeType's HVF driver |
| `freetype-10-avar-duplicate-from-coord` | Apple | Reads duplicate `avar` entries as CoreText does (PingFang Semibold) |
| `libass-01` to `libass-04` (`-named-instance-*`) | Apple | Picks the right named instance of a variable font |
| `linux-ffmpeg-vulkan-headers` | Linux | Builds FFmpeg's Vulkan code against the locked headers |

The libplacebo patches are applied in the order of their numbers, to the Apple
build only:

- `libplacebo-01-no-host-pointers-in-the-simulator.patch`
- `libplacebo-02-metal-backend.patch`: the native Metal backend, taken from a
  fork; its header names the source.
- `libplacebo-03-metal-match-moltenvk-colors.patch`
- `libplacebo-04-metal-skip-unchanged-hints.patch`
- `libplacebo-05-metal-commit-layer-changes.patch`
- `libplacebo-06-metal-failed-commands-are-not-busy.patch`
- `libplacebo-07-metal-format-signatures.patch`: pipelines built for one pixel
  format are not reused for another.
- `libplacebo-08-metal-private-textures.patch`
- `libplacebo-09-metal-batch-commands.patch`
- `libplacebo-10-metal-shader-cache.patch`
- `libplacebo-11-metal-simd-gather-msl24.patch`: MSL 2.4, SIMD-group reductions
  (`subgroup_size = 32` on Apple7 or newer GPUs; off in the iOS Simulator),
  4-texel `textureGatherOffset`, `max_mapped_vram`, and private device-only
  buffers.
- `libplacebo-12-metal-half-float-formats.patch`: `r16f`, `rg16f` and
  `rgba16f` textures that take 32-bit floats from the host, so lookup tables
  can be built on GPUs without 32-bit float filtering.
- `libplacebo-13-metal-nonstalling-staging.patch`: reusable write-combined
  staging ring and coalesced `MTLBlitCommandEncoder`, eliminating per-frame
  CPU-GPU stalls on busy buffer/texture uploads and per-draw transient
  vertex/index buffer allocations.
- `libplacebo-14-metal-stage-clear-compute-private.patch`: per-stage
  descriptor/push-constant binding via SPIRV-Cross reflection, deferred clears
  fused into raster `loadAction`, coalesced `MTLComputeCommandEncoder`,
  `MTLStorageModePrivate` for non-readable textures (LUTs, dither, subtitle
  atlases, software planes), and reusable swapchain FBO wrapper.

The patches `ffmpeg-01`, `mpv-vt-metal-device`, `libplacebo-11`,
`libplacebo-13` and `libplacebo-14` are there for throughput on every Apple
target. Decoded pixel formats, bit depth, color/HDR handling, scalers and mpv
defaults are unchanged.

Apple builds have two renderers that draw into a `CAMetalLayer` passed as
`--wid`:

- `gpu-context=moltenvk` (the default): Vulkan on MoltenVK.
- `gpu-context=metal`: libplacebo's Metal backend, which turns its shaders into
  MSL with SPIRV-Cross. It needs `gpu-api=auto` or `gpu-api=metal`;
  `gpu-api=vulkan` filters it out. `gpu-context=metal,moltenvk` with
  `gpu-api=auto` falls back to MoltenVK if Metal cannot start, and
  `current-gpu-context` tells which one is in use.

Not every Apple GPU can filter 32-bit float textures
(`MTLDevice.supports32BitFloatFiltering`; Apple's Metal Feature Set Tables
list it as optional on some Apple7 and Apple8 GPUs in iPadOS and do not list
it for older ones; Apple silicon Macs have it). Without it the Metal backend
keeps lookup tables in half floats, as the Vulkan backend does. SIMD-group
reductions need Apple7 and are not used below it. Setting the environment
variable `PL_MTL_BASELINE_GPU=1` makes any GPU take both of these paths, for
tests.

SPIRV-Cross is offered under Apache-2.0 or MIT (see the SPDX lines in its
sources and its `LICENSES` directory); this build uses it under MIT.

The Android build applies no libplacebo patch and has no Metal code.

Both Apple frameworks carry a `PrivacyInfo.xcprivacy` (at the framework root
on iOS, in `Resources` on macOS) from `config/privacy/`. `build-apple.sh` checks
with `tests/apple/check-privacy.sh` that the declared categories match the
system functions each library imports.

Apple builds use VideoToolbox hardware decode and the LGPL configuration. The iOS build uses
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
to keep the samples, the result tables and a thumbnail of each. It draws
with `vo=gpu-next` and VideoToolbox like the player, once with
`gpu-context=moltenvk` and once with `metal` (`VELOX_CONTEXTS` picks them). `FORMAT_VO=null` checks the
decoded frames without the GPU. With `--simulator UDID` the same samples are
played by the simulator slice; `run-ios.sh` does that with `FORMAT_VO=null`,
because drawing them crashes in the simulator GPU driver.

`tests/apple/run.sh --framework-dir dist/macos-arm64` draws two pictures into a
`CAMetalLayer` with both renderers, on `vo=gpu` and `vo=gpu-next`, and checks
their pixels before and after a resize.

`tests/apple/run-metal.sh --framework-dir dist/macos-arm64` tests
`gpu-context=metal` against `moltenvk`: what each sets on the layer for SDR, PQ
and HLG, a pixel comparison of the same frames (at most 1 apart, and again as a
GPU without 32-bit float filtering, where HDR to SDR may be 8 apart),
presentation, resize and 40 opens, leaks, Metal API validation, the fallback
from Metal to MoltenVK and changing `gpu-context` on a running player.

`tests/apple/run-audio-devices.sh --framework-dir dist/macos-arm64` reads the
audio device list and opens a device that does not exist, without making sound.
The Apple build also fails if the library has a symbol that none of its linked
libraries provides.

`tests/apple/run-ios.sh --framework-dir dist/ios-arm64-simulator` compiles the
smoke, subtitle, format and render tests as arm64 simulator executables and runs them with
`xcrun simctl spawn` on iOS 18.5 and 27.0. The render test runs with both
renderers and checks the same
four-color and letterbox pixel patterns as macOS and writes
`quadrants.png`/`portrait.png`. On the simulator it reads back the actually
presented `CAMetalLayer` drawable because MoltenVK's host-visible buffer path
(`newBufferWithBytesNoCopy`) aborts inside `MTLSimDevice` on current Xcode
simulators.

`tests/apple/ios-host/run.sh --xcframework-dir DIR` generates a temporary iOS
host Xcode project (no `.xcodeproj` is committed), embeds both xcframeworks,
plays a generated 3-second H.264-free PNG/PCM QuickTime clip with a subtitle
over `audiounit` and MoltenVK, verifies EOF and subtitle/audio/frame state, and
saves a frame screenshot. Its project file is generated by
`tests/apple/ios-host/gen_xcodeproj.py`; test clips are generated by
`tests/apple/ios-host/gen_clip.py`.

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

### Linux

Needs Ubuntu 24.04 on the architecture being built; there is no
cross-compilation.

```sh
scripts/fetch-sources.sh --platform linux
scripts/build-linux.sh x86_64        # or aarch64
scripts/package-linux.sh x86_64      # dist/libmpv-linux-x86_64{,-symbols}.tar.gz
```

Build packages: `ninja-build nasm pkg-config cmake g++ patch libwayland-dev
libwayland-bin libxkbcommon-dev libva-dev libdrm-dev libpipewire-0.3-dev
libpulse-dev libasound2-dev libfontconfig-dev libvulkan1`, and `meson>=1.11.0`.

To use a package, unpack it anywhere and point `pkg-config` at it:

```sh
PKG_CONFIG_PATH=/path/to/lib/pkgconfig pkg-config --cflags --libs mpv
```

FFmpeg, libplacebo, libass, FreeType, HarfBuzz, FriBidi, dav1d, zlib,
libstdc++ and the other dependencies are inside `libmpv.so.2`, and only
`mpv_*` and `velox_frames_*` are exported, so a process can also load the
system's own FFmpeg. The system provides, and an app has to depend on:

| Library | Ubuntu package |
| --- | --- |
| glibc 2.39 or newer | `libc6` |
| fontconfig | `libfontconfig1` |
| Wayland client and cursor | `libwayland-client0`, `libwayland-cursor0` |
| xkbcommon | `libxkbcommon0` |
| VA-API, DRM | `libva2`, `libva-wayland2`, `libva-drm2`, `libdrm2` |
| PipeWire, PulseAudio, ALSA | `libpipewire-0.3-0t64`, `libpulse0`, `libasound2t64` |
| Vulkan loader | `libvulkan1` |

`config/linux-allowed-libs.txt` is the list the build enforces.

Video goes through `vo=gpu-next` with Vulkan (`gpu-context=waylandvk`). There
is no X11 output: mpv's X11 code is GPL, so an LGPL build leaves it out.
Hardware decoding is available through VA-API (`hwdec=vaapi`), NVDEC
(`hwdec=nvdec`; the driver is loaded at run time) and Vulkan Video
(`hwdec=vulkan`). Audio goes through PipeWire, PulseAudio or ALSA.

CI tests decoding, subtitles, HTTP, preview frames and Wayland output with a
software Vulkan driver. Its machines have no GPU or sound card, so hardware
decoding and audio output are only checked to be built in.

### Windows

Cross-compiled on x86_64 Linux with the llvm-mingw release pinned in
`versions.env`, which the script downloads and checks.

```sh
scripts/fetch-sources.sh --platform windows
scripts/build-windows.sh x86_64      # or arm64
scripts/package-windows.sh x86_64    # dist/libmpv-windows-x86_64{,-symbols}.zip
```

Tools the scripts check for: `awk cmake curl df find grep head make meson nasm patch pkg-config python3 sed sort strings tar zip`.
CI on Ubuntu 24.04 also installs `ninja-build` and `meson>=1.11.0`.

The DLL imports only DLLs that are part of Windows
(`config/windows-allowed-dlls.txt` is the list the build enforces). Video output
is Direct3D 11 (`gpu-api=d3d11`, also `d3d11-output-mode=composition` with
`display-swapchain`), hardware decoding `d3d11va` or `nvdec-copy`, audio
`wasapi`. There is no Vulkan or OpenGL output.

CI runs the tests on Windows (x86_64 and arm64) with the software Direct3D
driver (WARP); `tests/windows/run.sh` needs MSVC `cl` and Python. Hardware
decoding and audio output are only checked to be built in.

### Adding a platform

1. Add its name to `VELOX_PLATFORMS` in `scripts/lib/common.sh`, to the
   platform column of the `sources.lock` entries it needs (comma-separated), and
   to the usage text of `scripts/fetch-sources.sh`. Then run
   `scripts/gen-third-party.sh`; runtimes linked from the toolchain are named in
   notes that script prints.
2. Add its section to `config/ffmpeg-flags.txt`, `config/ffmpeg-components.txt`
   and `config/mpv-options.txt`, and a list of the system libraries it may
   import (as `config/linux-allowed-libs.txt` and
   `config/windows-allowed-dlls.txt` do).
3. Write `scripts/build-<platform>.sh`, with its own dependency steps in
   `scripts/lib/deps-<platform>.sh`. It sets the `DEP_*` values described at
   the top of `scripts/lib/deps.sh` (compiler, flags, FFmpeg target arguments,
   mpv sections and link arguments), lists the mpv patches it needs with
   `apply_mpv_patches`, and runs the checks on the result. A cross build writes
   its meson cross file with `scripts/lib/meson-cross.sh`;
   `scripts/lib/artifacts.sh` has the shared checks and license staging.
4. Write `scripts/package-<platform>.sh` and the tests (`tests/<platform>/`).
5. Add new patches to `scripts/check-patches.sh`, add a workflow, and call it
   from `release.yml` with its files in the release, `SHA256SUMS` and the notes
   (`scripts/release-notes.sh`).

### Disk space

The build scripts stop when less than 2 GB is free in the build directory
(`VELOX_MIN_FREE_KB`, default 2097152 KiB). The scripts do not state a total
size requirement.

### Versions

Toolchain and target versions live in `versions.env`. Dependency versions and
hashes live only in `sources.lock`.

## Preview frames

The same library also exports six `velox_frames_*` functions that return one
small picture from a video by time, for scrub previews. The interface is in
`velox_frames.h`, shipped in `Libmpv.framework/Headers` and in the `include`
directory of the other packages. `tests/frames/run.sh dist/macos-arm64` tests a built
library, and `tests/frames/fuzz.sh` damages files under the sanitizers.

## Checks

### Local checks

Run these before opening a pull request. CI runs them too. CI does not build
the Apple libraries, so after a change that affects them also run
`scripts/release-apple.sh --build-only` on a Mac. It also runs
`tests/apple/run-internals.sh`, which links the static libraries of the macOS
build to test the asynchronous VideoToolbox decoding and the Metal shader cache.

```sh
shellcheck scripts/*.sh scripts/lib/*.sh tests/*.sh
scripts/check-sources-lock.sh
scripts/gen-third-party.sh --check
scripts/fetch-sources.sh --verify-only --platform all
tests/check-license.sh
tests/ffmpeg-components.sh
scripts/check-patches.sh
```

`check-patches.sh` downloads the sources into `build/src` and applies the
patches there.

`fetch-sources.sh --verify-only` downloads each source archive, checks it, and
deletes it, so it needs network access.

### Workflows

The workflows are in `.github/workflows/`:

- `lint.yml`: runs on pushes to `main`, on pull requests, and when `release.yml`
  calls it. It runs shellcheck on `scripts/`, `scripts/lib/` and `tests/*.sh`,
  checks `sources.lock` and `versions.env`, checks that `THIRD_PARTY.md` is
  current, verifies every source download, and runs the license and FFmpeg
  component test cases, and it applies every patch to the locked sources.
- `android.yml`: runs on pull requests that touch `scripts/`, `config/`,
  `tests/`, `sources.lock` or `versions.env`, on pushes to `main`, on manual
  dispatch, and when `release.yml` calls it. It builds the three ABIs, packages
  the two zips, and runs `scripts/test-android-emulator.sh` on an API 26 image
  and on an API 35 image with 16 KB pages. The builds and emulators run on x86_64
  Ubuntu because the NDK and emulator have no Linux arm64 host tools.
- `linux.yml`: runs when `android.yml` does. It builds `x86_64` and `aarch64`,
  each on a machine of that architecture, checks exports, dependencies, GLIBC
  version and license, and runs the tests in `tests/smoke`, `tests/frames` and
  `tests/linux` against the packaged library.
- `windows.yml`: runs when `android.yml` does. It cross-compiles `x86_64` and
  `arm64` on x86_64 Ubuntu with the llvm-mingw release pinned in
  `versions.env`, checks exports, imported DLLs, build paths, assembly and
  license, then on Windows runners of each architecture builds the test programs
  with MSVC against the packaged `mpv.lib` and runs the decode, subtitle, HTTP,
  video output (WARP, composition mode) and frame tests.
- `release.yml`: runs on `v*` tags and on manual dispatch. It checks that the
  tag equals `v<MPV_VERSION>-velox.<BUILD_REVISION>` from `versions.env` and that
  `MPV_VERSION` matches the mpv entry in `sources.lock`. It then runs the android,
  linux, windows and lint workflows and creates a draft release with the Android zips, the
  Linux archives, the Windows zips, the source archive and `SHA256SUMS`.

No workflow uses a macOS runner.

## Releasing

1. Set `BUILD_REVISION` in `versions.env`, write `release-notes/<version>.md`,
   and merge to `main`.
2. Tag that commit `v<MPV_VERSION>-velox.<BUILD_REVISION>`, push the tag, and
   wait for `release.yml` to create the draft release.
3. On an Apple Silicon Mac with Xcode, the iOS Simulator runtimes, host `ffmpeg`
   and an authenticated `gh`, check out the tag and run
   `scripts/release-apple.sh`.

The script refuses to run with uncommitted changes or when the tag is not the
current commit. It builds the three Apple slices, runs the smoke, subtitle,
render and format tests on macOS and on the iOS Simulator, packages the
xcframeworks, uploads them with an updated `SHA256SUMS`, checks a fresh download
of every file, and only then publishes the release. If the script fails, the
release stays a draft.

## Supported formats, codecs and protocols

The exact lists are in `config/ffmpeg-components.txt` (the FFmpeg allow-list:
`[common]`, plus `[apple]`, `[android]`, `[linux]` and `[windows]` sections) and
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
  Apple, MediaCodec on Android, VA-API, NVDEC or Vulkan on Linux, and D3D11VA or
  NVDEC on Windows.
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
- `scripts/lib/ffmpeg.sh`: `ffmpeg_component_flags <platform|all>`,
  `ffmpeg_flag_args <platform|all>`, `ffmpeg_configure_args <platform>`,
  `ffmpeg_check_configure_output <logfile|stdin>` (only catches a whole-list
  `did not match anything`; use `ffmpeg_verify_components` for per-component
  checks), `ffmpeg_verify_components <build-dir> <platform|all>`.
- `config/ffmpeg-components.txt` and `config/ffmpeg-flags.txt`: sections
  `[common]`, `[apple]`, `[android]`, `[linux]`, `[windows]`; `config/mpv-options.txt`: `key=value`
  meson options per section (`[common]`, `[apple]`, `[apple-macos]`,
  `[apple-ios]`, `[android]`, `[linux]`, `[windows]`).
- `scripts/check-license.sh`: accepts repeated `--lib`, optional
  `--ffmpeg-build`, `--mpv-build`, `--sources-lock`; omitted inputs are
  reported as skipped, while provided paths that do not exist fail.
