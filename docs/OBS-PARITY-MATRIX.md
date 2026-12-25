# Bloody-OBS 1:1 OBS Studio 33.0.1 Parity Matrix and Optimization Catalog

Generated from read-only inspection of installed OBS Studio `33.0.1` (`/Applications/OBS.app`), upstream `obsproject/obs-studio` tag `33.0.1`, `obs-browser`, and `anomalyco/blood v0.0.22` (`2026-12-25`).

## Phase legend
- **P0:** Feasibility spike and verified vertical slice (Blood core + Metal/D3D12 zero-copy compositor + capture + browser source + hardware encode + benchmark harness).
- **P1:** Daily driver (scenes, transforms, display/window/camera/image/color/browser/audio sources, mixer, Cut/Fade transitions, H.264/HEVC hardware encode, Hybrid MP4/MKV, RTMP/RTMPS, profiles/collections, basic hotkeys).
- **P2:** Browser parity and filters (nested scenes/groups, blend modes, undo/redo, browser interact/audio/`window.obsstudio`/Chrome fallback, media/text/slideshow sources, GPU video filters + LUTs, audio filters + monitoring + PTT, docks, stats, screenshots).
- **P3:** Pro streaming and audio (Studio Mode, projectors, HDR/P010, Game Capture on Windows, AV1/x264/SVT-AV1/ProRes, Opus/FLAC/PCM, SRT/RIST/WHIP, dynamic bitrate, Replay Buffer, Virtual Camera, RNNoise, OBS profile/scene import, Safe Mode).
- **P4:** Automation and ecosystem (obs-websocket v5, Lua/Python scripting, VST 2.x hosting, custom browser docks, plugin manager, automatic scene switcher).
- **P5:** Full 1:1 polish (multi-canvas, VLC/Syphon/DeckLink/AJA, NVIDIA video effects, multitrack enhanced broadcasting, AU/VST3 beyond OBS, updater, localization, themes).

## Blood v0.0.22 package acceleration key
- `G` = `pkg/gpu` (pure-Blood zero-alloc contracts + `Gpu.Sim`, no native driver)
- `A` = `pkg/audio` (pure-Blood zero-alloc DSP, resampler, ring buffer, LUFS/dB meters, no device I/O)
- `C` = `pkg/color` (color spaces, transforms, `.cube` LUT parsing)
- `I` = `pkg/image` (decode/resize/PNG encode)
- `S` = `pkg/shader` (MSL/WGSL generation)
- `T` = `pkg/timeline` (frame/shutter timing)
- `H` = `pkg/http` (HTTP/WebSocket framing; TLS is unaudited so use OS TLS for RTMPS/WSS)
- `L` = `pkg/lua` (sandboxed Lua 5.1)
- `U` = `pkg/ui` (native Metal macOS + D3D12 Windows GPU UI; 64 external texture slots; zero-copy `bind_external` on macOS, CPU `upload_external` on Windows; left-click only in v0.0.22)
- `native` = thin C/ObjC/C++ OS shim behind `include/bloody_host.h`

## 1. Feature parity matrix

### 1.1 Core engine and scene graph
| Feature | Phase | Acceleration |
|---|---|---|
| Compositor, base canvas, output resolution, integer/fractional FPS | P0 | G, T, native |
| Preview display | P0 | U (`ExternalSlot`) |
| Scenes, source list, order, visibility, lock | P1 | U |
| Transforms: position, scale, rotation, alignment, flip, crop, bounds, Edit Transform | P1 | U, G (`DeviceBox`) |
| Preview editing: drag, handles, snapping, zoom, lock preview | P1 | U |
| Shared source references, copy/paste (reference or duplicate) | P1 | Blood core |
| Downscale filters (bilinear, area, bicubic, Lanczos) | P1 | S, native |
| Nested scenes, groups, per-item scale filtering, blend modes, deinterlacing, undo/redo | P2 | S, G, U |
| Studio Mode, T-bar, quick transitions, projectors, multiview | P3 | U, T |
| Color formats NV12/I420/I444/P010/P216/P416/BGRA, 601/709/2100, HDR PQ/HLG | P1 (NV12/709), P3 (all) | C, native |
| Multiple canvases | P5 | G |

### 1.2 Sources
| Feature | Platform | Phase | Acceleration |
|---|---|---|---|
| Display capture (ScreenCaptureKit / WGC+DXGI) | both | P0 | native, U |
| Browser Source core (URL, size, FPS, alpha, custom CSS, Auto/WebKit/Servo/Chrome engine) | both | P0/P1 | native, U |
| Window capture (SCK / WGC+BitBlt), Application capture (macOS) | both | P1 | native |
| Video Capture Device (camera, capture cards) | both | P1 | native |
| Image, Color Source | both | P1 | I, G, C |
| Audio input/output capture, global audio devices (2 desktop, 4 mic) | both | P1 | A, native |
| Browser Source full (audio reroute, Interact, refresh, shutdown-when-hidden, `window.obsstudio`) | both | P2 | native, H |
| Application Audio Capture, Text, Media Source (HW decode), Image Slide Show | both | P2 | A, U, T, I, native |
| Game Capture (hook injection, anti-cheat compatible) | Win | P3 | native |
| VLC, Syphon, DeckLink, AJA, legacy capture import | both | P5 | native |

### 1.3 Video filters
- **P2:** Crop/Pad, Scaling/Aspect Ratio, Color Correction, Apply LUT (`.cube`/PNG), Chroma Key, Color Key, Luma Key, Sharpen, Scroll, Image Mask/Blend, Render Delay, Async Video Delay.
- **P3:** HDR Tone Mapping, SDR-to-HDR compose.
- **P5:** NVIDIA Broadcast video effects (Windows).

### 1.4 Audio mixer and filters
- **P1:** Per-source volume, mute, peak/magnitude/LUFS meters, balance, mono downmix, sync offset, 48/44.1 kHz stereo, 6-track internal routing model.
- **P2:** Audio monitoring + duplicate prevention, Advanced Audio Properties, mixer layouts, push-to-talk/mute, Gain, Invert Polarity, Noise Gate, Compressor with sidechain ducking, Expander, Upward Compressor, real-time Limiter, 3-band EQ.
- **P3:** 6-track UI routing, surround up to 7.1, Noise Suppression (RNNoise/Speex/NVIDIA).
- **P4:** VST 2.x plugin hosting with editor UI.
- **P5:** AU and VST3 hosting (beyond OBS parity).

### 1.5 Transitions
- **P1:** Cut, Fade, duration.
- **P2:** Swipe, Slide, Fade to Color, Luma Wipe, per-scene Transition Override.
- **P3:** Stinger (track matte, audio fade, transition point), per-item Show/Hide transitions.

### 1.6 Encoders, outputs and streaming
- **P0/P1:** H.264/HEVC hardware (VideoToolbox on macOS, NVENC/AMF/QSV on Windows), AAC audio, Hybrid/Fragmented MP4 and MKV, RTMP/RTMPS with auto-reconnect (OS TLS).
- **P2:** Screenshots (source and program).
- **P3:** AV1 hardware (Windows), x264/SVT-AV1/AOM/OpenH264, ProRes (macOS), Opus/ALAC/FLAC/PCM, MOV/FLV/TS/HLS, pause/split/chapters/remux, 76 service presets, SRT/RIST/WHIP+simulcast, dynamic bitrate, stream delay, Replay Buffer, Virtual Camera (macOS CMIO / Win DirectShow).
- **P5:** Custom FFmpeg output, Multitrack Enhanced Broadcasting, VOD track, captions.

### 1.7 Workflow, automation and extensibility
- **P1:** Profiles, Scene Collections (JSON/TOML), Settings core, basic global hotkeys.
- **P2:** Stats panel, status bar, log files, docks (float/lock/reset), source toolbar, context menus.
- **P3:** OBS profile/scene collection importer, missing-files check, Safe Mode, crash reports, full hotkeys.
- **P4:** `obs-websocket` v5 protocol, Lua (`pkg/lua`) and Python scripting, Custom Browser Docks, Plugin Manager, automatic scene switcher, output timer.
- **P5:** Auto-Configuration Wizard, Twitch/YouTube/Restream sign-in docks, small stable C plugin ABI (replacing full legacy `libobs` ABI), themes, localization, updater.

## 2. Top 10 OBS bottlenecks and Bloody-OBS targets

Test scenarios (same machine, same scene files, same encoder config, alternating A/B runs, summed memory footprint across app + all helper/XPC/WebView processes):
- **S0 (Idle):** Preview visible, 1 static image, no recording/streaming.
- **S1 (Active 1080p60):** Display capture + camera + mic + 3 animated 1080p60 browser sources + hardware H.264 recording.

| # | OBS Studio 33.0.1 root cause (`file:line`) | Bloody-OBS countermeasure | Target gate |
|---|---|---|---|
| 1 | Bundled CEF is 342 MB of 550 MB app (measured); multi-process RAM bloat per browser source. | Default system WebKit (macOS) / Servo (Windows); opt-in per-source Chrome fallback (WebView2 Win / external Chrome macOS). | macOS bundle `<= 40 MB`; Windows core `<= 40 MB` (+ Servo measured separately); S1 total RAM `<= 600 MB`. |
| 2 | Unconditional full redraw every tick even when idle (`obs-video.c:539-547`). | Damage-driven scene graph with source generation counters; zero GPU submits when idle with no active outputs. | S0 CPU `<= 0.5%` (of 1 core), `0` GPU submits in 60 s idle; update latency `<= 2` frames on change. |
| 3 | Preview rendering blocks program thread (`obs-video.c:94-115, 1124-1127`). | Dedicated decoupled preview queue; drop preview frames first; pause preview when occluded. | `0` skipped program frames during resize/Studio Mode/projector; program GPU p99 `<= 2.0 ms`. |
| 4 | macOS VideoToolbox copies NV12 planes row-by-row on CPU (`encoder.c:1450, 1122-1147`) with 2-frame lag. | Metal compute/render directly to IOSurface-backed NV12/P010 `CVPixelBuffer` handed zero-copy to VideoToolbox and Virtual Camera. | S1 capture-to-encoded-packet p99 `<= 33 ms`; zero full-frame CPU copies in Instruments; app CPU `<= 10%` excl. web processes. |
| 5 | `obs-browser` destroys/recreates texture every accelerated paint under global graphics lock (`browser-client.cpp:455-466`). | Cache imported GPU textures by surface ID; lock-free latest-frame-wins atomic swap; dirty-rect updates. | 3 animated 1080p60 pages: handoff p99 `<= 0.1 ms`, `0` steady-state texture allocs, `0` skipped frames. |
| 6 | Intermediate `texrender` allocated per filter and nested item (`obs-source.c:4434-4445`, `obs-scene.c:736`). | Uber-shader fusion for point filters; frame-lifetime pooled render targets; static filter chain caching. | 10 items with crop+color+key: GPU p99 `<= 2.0 ms`, target pool `<= 100 MB`. |
| 7 | Media hardware decode reads back to CPU (`decode.c:309`) + `sws_scale` (`media.c:404`) + 30-frame cache. | Keep decoded surfaces on GPU; shader color convert; 3-4 frame ring. | 4x 1080p60 H.264 loops: added CPU `<= 5%`, added RAM `<= 120 MB`, zero CPU pixel transfers. |
| 8 | Audio buffering ticks (`obs-audio.c:333,381`, `obs.c:1620`) only increase up to ~960 ms and never shrink. | 5-10 ms zero-alloc audio blocks (`pkg/audio`); per-source adaptive jitter buffers with drift correction that shrink back down. | After 500 ms single-source stall, global audio latency returns `<= 30 ms` within 5 s; A/V drift `<= +/-10 ms` over 1 hour. |
| 9 | Heavy startup: ~30 dynamic plugins, Qt (~60 MB), FFmpeg/x264 (~77 MB), CEF (342 MB). | Static Blood core; lazy-load browser engine, scripting, software encoders, SRT on first use; OS codecs first. | Cold start first preview frame p95 `<= 500 ms`; S0 RAM `<= 120 MB`. |
| 10 | SCK queue depth 8 (`mac-sck-common.m:201`); Replay Buffer holds 500 MB in RAM + child process pipe copy (`obs-ffmpeg-mux.c:310,633,1244`). | Queue depth 3; capture at target output scale; disk-backed replay ring with tiny RAM index; zero-copy packet fan-out. | 5K->1080p60 capture surfaces `<= 100 MB`; 5-min 20 Mbps replay added RAM `<= 64 MB`, save `<= 1 s`. |
