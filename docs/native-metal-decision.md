# Apple Native Metal Rendering Decision Record

Related: #7, #20

## Context

`velox-mpv-builds` currently defaults to `vo=gpu-next` with `gpu-context=moltenvk` on macOS and iOS. As tracked in #7, we evaluated alternatives to MoltenVK to reduce translation overhead and prepare for lower-power Apple playback.

Three options were considered:

1. **`libplacebo` native Metal backend (`gpu-context=metal`)** — implemented in #20 as plain patches in `config/patches/` (a 3,314-line backend patch, five fix patches totaling 408 lines, and a 417-line mpv context).
2. **A dedicated lightweight `vo_metal` renderer** — custom Metal video output with precompiled `.metallib` shaders, bypassing `libplacebo`.
3. **`AVSampleBufferDisplayLayer` system passthrough** — handing decoded `CVPixelBuffer` frames directly to the Apple display engine (also a required source for system Picture in Picture).

## Decision

1. **Keep `moltenvk` as the default and ship `gpu-context=metal` (#20) as an opt-in backend.** Do not drop MoltenVK until the Metal path has been measured and proven on real iPhone hardware.
2. **Do not build a separate `vo_metal` renderer.** #20 already delivers a working native Metal backend inside `config/patches/` with full `libplacebo` feature parity. A custom renderer would drop downscaling prefiltering (aliasing on 4K-to-iPhone downscales), 10-bit dithering, picture controls (brightness, contrast, saturation, gamma, hue, fit/fill/stretch, `video-crop`, HDR-to-SDR toggle, `video-target-params`), 4:2:2/4:4:4/paletted/10-bit RGB software formats, dynamic peak detection, gamut mapping, HDR10+, film grain, and full Dolby Vision profile 5 reshaping.
3. **Keep 10-bit PQ + `CAEDRMetadata` for HDR output** (4 bytes/pixel, system-managed brightness and headroom) rather than switching to `RGBA16Float` (8 bytes/pixel) with manual headroom tracking.
4. **Configure `libplacebo`'s shader cache in `velox-app` first** before investigating renderer changes for cold-start first-frame latency, and verify that the cache directory works inside the iOS sandbox.
5. **Defer `AVSampleBufferDisplayLayer` to a separate post-v1 experiment.** When built, it must address:
   - Subtitles rendered in a transparent overlay layer above the sample buffer layer (rather than leaving passthrough whenever subtitles are enabled); for Picture in Picture, where the system only shows the sample buffer layer, subtitles must be composited into frames (e.g., via the per-frame `IOSurface` callback in #20's Metal swapchain once exposed by mpv).
   - Choosing GPU vs. system layer per file (avoiding mid-playback HDR tone-mapping jumps), keeping Dolby Vision profile 5 on the GPU path, timestamped frame queuing against a timebase with background-return flush, and host-app support for the second layer type.
6. **Apple merge gate:** GitHub Actions runs on Linux ARM and does not compile Apple slices. Any PR modifying Apple code must pass `scripts/release-apple.sh --build-only` and the Apple test suite on a Mac before merging, with the verification recorded in the PR description.

## Measured Results (Pre-Merge Baseline)

### macOS arm64 (`#20` Metal vs. MoltenVK, measured before #13–#19 landed)

| Metric / Check | Measured Result |
| --- | --- |
| 25 picture comparisons (Metal vs. MoltenVK) | At most 1/255 channel difference |
| 54 sample files across codecs and pixel formats | 0 failures on both paths |
| 40 open/close cycles (leak check) | No leaks |
| Metal API validation | Clean |
| Hardware decoding | `videotoolbox`, zero-copy |
| Live `gpu-context` switch during playback | 15–30 ms, playback continues |
| CPU time (Mac arm64, 4K60 10-bit, 30 s, 3 runs each) | MoltenVK: `4.2 / 5.0 / 4.9 s`; Metal: `3.0 / 3.2 / 3.7 s` (~30% less CPU time) |

Note: GPU timers across Vulkan/MoltenVK and Metal are not directly comparable, and reduced host CPU time does not translate 1:1 to phone battery savings where decoder, GPU passes, and display dominate.

### iPhone Single-Slice Binary Size

| Component | Measured Size (iPhone slice) |
| --- | ---: |
| `MoltenVK` (single slice; xcframework is ~11 MB across 3 slices) | 3.58 MB |
| `libmpv` (MoltenVK only) | 18.57 MB |
| `libmpv` (with `#20` Metal backend) | 20.93 MB |
| Net saving from dropping MoltenVK later (excl. Vulkan code removal) | ~1.2 MB |

### Known Trade-offs of `#20`

- Derived from a third-party `libplacebo` Metal branch not yet upstream; five issues have already been patched in `config/patches/libplacebo-03..07` (layer colors, redundant color hints, layer updates outside a transaction, failed command buffers counted as busy, and pipeline reuse across pixel formats).
- Requires rebasing on `libplacebo` upgrades (mostly new files, keeping conflicts bounded).
- Not yet benchmarked on physical iPhone hardware.

## Evaluation Criteria for Future Changes (Targets, Not Yet Measured)

Before making `gpu-context=metal` the default, dropping MoltenVK, or reconsidering a dedicated renderer, measure on a physical iPhone (same clip, fixed brightness, MoltenVK vs. `#20` Metal):

- **Target measurements (30-minute playback):** battery drain, thermal state, CPU time, and dropped frames.
- **Target measurements (startup):** file-open to first-frame latency with both cold and warm `libplacebo` shader caches.
- **Bar for any future custom renderer:** must pass `tests/formats`, match current output quality in picture comparisons, and support all picture controls and HDR properties required by `velox-app`.
