#!/usr/bin/env bash
# Print English release notes for the given release tag.
# Usage: scripts/release-notes.sh <tag>   (e.g. v0.42.0-velox.1)
# Compatible with macOS bash 3.2 and Linux bash.

set -euo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "${_script_dir}/lib/common.sh"
unset _script_dir

[ "$#" -eq 1 ] || die "usage: scripts/release-notes.sh <tag>"
TAG="$1"
load_versions
validate_sources_lock

version_of() {
  local name="$1"
  local found=""
  while IFS=$'\t' read -r n v t u r l p; do
    : "$t" "$u" "$r" "$l" "$p"
    if [ "$n" = "$name" ]; then
      found="$v"
      break
    fi
  done < <(lock_entries)
  [ -n "$found" ] || die "dependency not found in sources.lock: ${name}"
  printf '%s\n' "$found"
}

VERSION="${TAG#v}"
cat <<EOF
# velox-mpv ${TAG}

Pre-release of the LGPL libmpv package built for Velox.
EOF

# Changes of this release, written by hand.
if [ -f "${REPO_ROOT}/release-notes/${VERSION}.md" ]; then
  echo
  cat "${REPO_ROOT}/release-notes/${VERSION}.md"
fi

echo
echo "## Preview frames"
echo
echo "The library also exports the \`velox_frames_*\` functions, declared in \`velox_frames.h\`."
echo
echo "## Patches"
echo
for patch_file in "${REPO_ROOT}"/config/patches/*.patch; do
  echo "- \`${patch_file##*/}\`"
done

cat <<EOF

## Versions

- mpv: ${MPV_VERSION}
- FFmpeg: $(version_of ffmpeg)
- libplacebo: $(version_of libplacebo)
- libass: $(version_of libass)
- FreeType: $(version_of freetype)
- HarfBuzz: $(version_of harfbuzz)
- FriBidi: $(version_of fribidi)
- libunibreak: $(version_of libunibreak)
- dav1d: $(version_of dav1d)
- glslang: $(version_of glslang)
- MoltenVK: $(version_of moltenvk-all)
- Vulkan-Headers: $(version_of vulkan-headers)
- fontconfig: $(version_of fontconfig)
- expat: $(version_of expat)

## License

The bundled binaries are distributed under the GNU Lesser General Public
License (LGPL), version 2.1 or later. Third-party components and their
licenses are listed in \`THIRD_PARTY.md\` and \`LICENSE\` inside the packages.
The corresponding source code is provided in
\`velox-mpv-sources-${VERSION}.tar.zst\`, including the original source
archives for every locked dependency and our build patches, config and scripts.

## Supported platforms and architectures

- macOS ${MACOS_MIN_VERSION}+ (arm64): \`Libmpv.xcframework.zip\`,
  \`MoltenVK.xcframework.zip\`, \`dSYMs.zip\`
- iOS ${IOS_MIN_VERSION}+ (arm64 device) and iOS Simulator (arm64):
  \`Libmpv.xcframework.zip\`, \`MoltenVK.xcframework.zip\`, \`dSYMs.zip\`
- Android API ${ANDROID_MIN_API}+ (arm64-v8a, armeabi-v7a, x86_64):
  \`libmpv-android.zip\` (stripped libraries), \`libmpv-android-symbols.zip\`
  (unstripped libraries for symbolication)
- Linux (x86_64, aarch64), glibc ${LINUX_MAX_GLIBC}+ (Ubuntu 24.04 or newer), Wayland:
  \`libmpv-linux-<arch>.tar.gz\`, \`libmpv-linux-<arch>-symbols.tar.gz\` (debug symbols)
- Windows 10 or later (x86_64, arm64), Direct3D 11:
  \`libmpv-windows-<arch>.zip\`, \`libmpv-windows-<arch>-symbols.zip\` (PDB)

## Verification

Verify the downloaded files against \`SHA256SUMS\`:

\`\`\`sh
shasum -a 256 -c SHA256SUMS   # macOS
sha256sum -c SHA256SUMS       # Linux
\`\`\`

The Android, Linux and Windows libraries and the source archive are built by GitHub Actions and
carry build provenance attestations:

\`\`\`sh
gh attestation verify libmpv-android.zip --repo velox-media-studio/velox-mpv-builds
\`\`\`

The Apple libraries (\`Libmpv.xcframework.zip\`, \`MoltenVK.xcframework.zip\`,
\`dSYMs.zip\`) are built from the tagged commit on the maintainer's Mac with
\`scripts/release-apple.sh\`. They have no provenance attestation; check them
against \`SHA256SUMS\`.

The source archive contains \`sources.lock\`, \`versions.env\`, the build patches
under \`patches/\` and \`config/patches/\`, and \`scripts/\`. Original tarballs
are under \`sources/<name>/\` with SHA-256 values matching \`sources.lock\`; git
dependencies are archived with their git metadata so the pinned commit and
submodules can be checked offline.

## Rebuilding and replacing the libraries

Fetch and verify the locked sources, then build the required slices or ABIs:

\`\`\`sh
scripts/fetch-sources.sh --platform all
VELOX_JOBS=3 scripts/build-apple.sh --slice macos-arm64
VELOX_JOBS=3 scripts/build-apple.sh --slice ios-arm64
VELOX_JOBS=3 scripts/build-apple.sh --slice ios-arm64-simulator
scripts/package-apple.sh --input dist --out dist
scripts/build-android.sh --abi arm64-v8a
scripts/build-android.sh --abi armeabi-v7a
scripts/build-android.sh --abi x86_64
scripts/package-android.sh --input dist/android --out dist
scripts/build-linux.sh x86_64   # or aarch64, on a machine of that architecture
scripts/package-linux.sh x86_64
scripts/build-windows.sh x86_64   # or arm64, on x86_64 Linux
scripts/package-windows.sh x86_64
\`\`\`

On Apple platforms, replace the dynamic libraries in the application bundle
or framework with the rebuilt \`Libmpv.framework\` and \`MoltenVK.framework\`,
then re-sign the application. On Android, replace \`libmpv.so\` in the
application's \`jniLibs/<abi>\` directory. Keep \`LICENSE\` and
\`THIRD_PARTY.md\` with the redistributed binaries. See \`README.md\` for the
full build and packaging details.
EOF
