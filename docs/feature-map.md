# Bloody-OBS 1:1 OBS Studio 33.0.1 Feature Verification Map

Authoritative checklist of every OBS Studio 33.0.1 feature row, its Bloody-OBS implementation location, current status, and live verification gate. Every row must reach `verified` on real macOS and Windows hardware before declaring 1:1 parity complete.

Status legend:
- `verified`: implemented, wired in `bobs.app`, and verified by a live test or hardware run.
- `crate-verified`: implemented and unit-tested in its crate, not yet wired end-to-end in `bobs.app`.
- `in-progress`: actively being built in an active parallel workstream.
- `missing`: not yet implemented.

## 1. Core engine and scene graph

| Feature | Crate / Host | Status | Live verification target |
|---|---|---|---|
| Base/output canvas, integer & fractional FPS, PLL clock | `crates/engine`, `host/` | `verified` | 3600-tick jitter <= 1.0 ms (0.0078 ms measured) |
| Zero-copy preview display underlay | `crates/shell`, `host/native/{macos,windows}` | `verified` | macOS G1 + Windows child swapchain |
| Scenes, source list, order, visibility, lock | `crates/doc`, `crates/shell` | `crate-verified` | Add/reorder/toggle/lock in live app |
| OBS Transforms (pos, scale, rot, align, flip, crop, bounds) | `crates/doc`, `crates/compose` | `crate-verified` | Fix-R2 + live transform visual check |
| Preview editing (drag, handles, snapping, zoom, lock) | `crates/shell`, `app/` | `missing` | Interactive drag/resize/snap in app |
| Shared source references, copy/paste (ref or duplicate) | `crates/doc`, `crates/shell` | `crate-verified` | Duplicate ref/copy in live UI |
| Downscale filters (bilinear, area, bicubic, Lanczos) | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 downscale check |
| Nested scenes and groups | `crates/doc`, `crates/compose` | `crate-verified` | Group visibility + nested render in app |
| Per-item scale filtering and blend modes (sRGB off) | `crates/compose`, `host/` | `crate-verified` | All 7 blend modes verified Metal + D3D11 |
| Deinterlacing modes | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 filter check |
| Undo / redo stack (128 levels) | `crates/doc`, `crates/shell` | `crate-verified` | Undo/redo across all doc mutations |
| Studio Mode, T-bar, quick transitions | `crates/compose`, `crates/shell` | `crate-verified` | Live dual preview/program + T-bar scrub |
| Color formats (NV12/I420/I444/P010/BGRA), 601/709/2100, HDR PQ/HLG | `crates/fx`, `host/` | `in-progress` | NV12 verified; P010/HDR encode pending |
| Projectors (source/scene/preview/program) & Multiview | `crates/compose`, `app/` | `crate-verified` | Open live projector & multiview OS windows |
| Multi-canvas (16:9 + 9:16 vertical + custom) | `crates/studio`, `app/` | `crate-verified` | Dual-canvas encode & linked scene switch |

## 2. Sources

| Feature | Platform | Crate / Host | Status | Live verification target |
|---|---|---|---|---|
| Display capture (SCK / DXGI+WGC) | both | `host/` | `verified` | Live 1080p60 capture, `readback_bytes == 0` |
| Window capture (SCK / WGC+BitBlt) | both | `host/` | `in-progress` | Live window capture macOS + Windows |
| Application capture | macOS | `host/native/macos` | `in-progress` | Live SCK app capture |
| Game Capture (DXGI/D3D11/D3D12/Vulkan hook) | Windows | `host/native/windows` | `missing` | Capture 3D game/test app on RTX 5080 |
| Video Capture Device (camera / capture card) | both | `host/` | `in-progress` | Live AVFoundation + MF camera capture |
| Image source (PNG/JPEG/WebP/GIF) | both | `app/`, `host/` | `missing` | Decode via `pkg/image`, upload GPU texture |
| Image Slide Show | both | `crates/studio`, `app/` | `crate-verified` | Auto/manual/shuffle slide transitions |
| Color Source | both | `crates/compose`, `host/` | `verified` | Solid RGBA quad Metal + D3D11 |
| Browser Source (WebKit macOS / Servo 0.9.0 Win / Chrome fallback) | both | `host/`, `servo_bridge` | `crate-verified` | WebKit macOS + real Servo 0.9.0 DXGI + WebView2 Win verified; 20-page suite live next |
| Browser full (audio reroute, Interact, custom CSS, `window.obsstudio`, watchdog) | both | `host/`, `crates/engine` | `in-progress` | Kill worker -> recover <= 3 s |
| Audio input & output capture + global devices (2 desktop, 4 mic) | both | `host/`, `crates/doc` | `in-progress` | Live mic + desktop loopback macOS + Win |
| Application Audio Capture | both | `host/` | `in-progress` | SCK macOS + Win11 process loopback |
| Text source (CoreText macOS / DirectWrite Win, outline/shadow/file/chat-log) | both | `host/`, `app/` | `missing` | Render styled text + live file reload |
| Media Source (HW decode zero-readback, loop, speed, controls, network) | both | `host/`, `app/` | `missing` | 4x 1080p60 loops, `readback_bytes == 0` |
| Syphon (macOS) / VLC / DeckLink / AJA (optional plugins) | both | `crates/studio` plugin ABI | `missing` | Plugin SDK hook verification |

## 3. Video filters

| Filter | Code | Crate / Host | Status | Live verification target |
|---|---|---|---|---|
| Color Correction | 16 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Chroma Key | 17 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Luma Key | 18 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Crop / Pad | 19 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Sharpen | 20 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Apply LUT (`.cube` 3D) | 21 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Color Key | 22 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Scroll | 23 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Image Mask / Blend | 24 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Scaling / Aspect Ratio | 25 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| HDR Tone Mapping | 26 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Deinterlace | 27 | `crates/fx`, `host/` | `crate-verified` | Metal + D3D11 live GPU pass |
| Uber-shader point-filter fusion | fused | `crates/fx`, `host/` | `crate-verified` | 10 filtered items GPU p99 <= 2.0 ms |
| Render Delay & Async Video Delay | ring | `crates/engine`, `host/` | `missing` | Delayed frame ring check |

## 4. Audio mixer and filters

| Feature | Crate / Host | Status | Live verification target |
|---|---|---|---|
| 6 mix tracks, per-source volume/mute/balance/mono/signed sync | `crates/mix` | `crate-verified` | 0 allocs, p99 <= 1.0 ms |
| Peak, peak-hold, magnitude, clip, EBU R128 LUFS / True-Peak meters | `crates/mix` | `crate-verified` | Live UI meter feed |
| Monitoring bus (`Off`/`MonitorOnly`/`MonitorAndOutput`) + duplicate prevention | `crates/mix`, `host/` | `in-progress` | Live headphone monitor <= 20 ms |
| Gain, Invert Polarity, Noise Gate, Compressor+Sidechain, Limiter, Expander, Upward Compressor, 3-Band EQ | `crates/mix` | `crate-verified` | 6 strips x 8 filters p99 0.43 ms |
| Real-time Noise Suppression (480-sample spectral / RNNoise) | `crates/mix` | `crate-verified` | 23-30 dB noise drop, <0.1 dB tone loss, 0 allocs |
| Push-to-Talk / Push-to-Mute with hold delay | `crates/mix`, `crates/ctl` | `crate-verified` | Hotkey PTT/PTM hold ramp test |
| Surround layouts up to 7.1 | `crates/mix` | `crate-verified` | ITU-R BS.775 / OBS rematrix verified |
| VST 2.x / AU / VST3 audio plugin hosting | `host/` | `missing` | Load + process real OS audio plugin |

## 5. Transitions

| Transition | Crate / Host | Status | Live verification target |
|---|---|---|---|
| Cut, Fade | `crates/compose`, `host/` | `verified` | Live scene switch |
| Swipe, Slide, Fade to Color, Luma Wipe, Stinger | `crates/compose`, `host/` | `crate-verified` | Live transition render + T-bar |
| Per-scene Transition Override & per-item Show/Hide transitions | `crates/doc`, `crates/compose` | `in-progress` | Per-scene override check |

## 6. Encoders, outputs and streaming

| Feature | Crate / Host | Status | Live verification target |
|---|---|---|---|
| VideoToolbox H.264 & HEVC (macOS, zero readback) | `host/native/macos` | `verified` | GPU p50 0.11 ms, `readback_bytes == 0` |
| NVENC H.264, HEVC & AV1 (Windows RTX 5080, zero readback) | `host/native/windows` | `verified` | H.264/HEVC/AV1 90f decoded on RTX 5080, `readback_bytes == 0` |
| ProRes (macOS) & optional software encoders (x264/SVT-AV1/Opus/FLAC) | `host/` | `missing` | Encode + decode verification |
| AAC audio encode + `edts`/`elst` A/V priming sync | `host/`, `crates/mux` | `verified` | macOS 0.146 ms offset (<= 20 ms gate) |
| fMP4, Hybrid MP4 (pause/split/chapters), MKV, FLV, HLS | `crates/mux` | `crate-verified` | 25/25 `ffmpeg`-decoded real media outputs |
| Live RTMP / RTMPS (OS TLS), Enhanced RTMP v2, auto-reconnect, Dynamic Bitrate | `crates/net`, `crates/mux` | `crate-verified` | Loopback RTMP/RTMPS verified; 1h live ingest next |
| WHIP (HTTP/SDP) + SRT / RIST | `crates/net` | `in-progress` | WHIP loopback verified; SRT/RIST pending |
| Disk-backed Replay Buffer (<2 MB RAM index) | `crates/engine`, `app/` | `crate-verified` | Save 60 s replay <= 1 s |
| Virtual Camera (macOS CMIO / Windows DirectShow) | `host/` | `missing` | Open 1080p30 stream in consumer app |
| Program & Source Screenshots (PNG) | `app/` (`pkg/image`) | `missing` | Save + decode valid PNG |
| OBS `services.json` streaming presets + Stream Delay FIFO | `crates/mux`, `crates/studio` | `crate-verified` | 76 OBS presets + 368 servers parsed; delay FIFO verified |

## 7. Workflow, automation and extensibility

| Feature | Crate / Host | Status | Live verification target |
|---|---|---|---|
| Lxxvii GPU UI (scenes, sources, mixer, transitions, controls, settings, stats) | `crates/shell`, `app/` | `crate-verified` | Live interactive macOS + Windows window |
| Docks (float/lock/reset), right-click context menus, Custom Browser Docks | `crates/shell`, `host/` | `missing` | Float/dock + context menu interaction |
| Profiles, Scene Collections JSON, real OBS Studio 33 importer | `crates/doc`, `app/` | `crate-verified` | Imported all 4 real macOS OBS collections |
| Auto-Configuration Wizard, Safe Mode, Crash Reports, Missing Files check | `crates/studio`, `app/` | `crate-verified` | Dirty exit -> Safe Mode + relink missing |
| OS Global Hotkeys (`CGEventTap`/Carbon + `RegisterHotKey`) | `host/`, `crates/ctl` | `missing` | Trigger scene switch while unfocused |
| `obs-websocket` v5 live TCP/WS server (120 requests, auth, events, batches) | `crates/ctl`, `crates/net` | `crate-verified` | Loopback live WS server verified; OBS 33 live parity next |
| Sandboxed `obslua` Lua 5.1 scripting + `obspython` Python scripting | `crates/script`, `host/` | `crate-verified` | Load real OBS Lua & Python scripts |
| Automatic Scene Switcher & Output Timer | `crates/ctl`, `app/` | `crate-verified` | Title match switch + timed stop |
| Small C Plugin ABI & Plugin Manager | `crates/studio`, `host/`, `plugins/` | `verified` | ASan+UBSan dynamic `.dylib` load/process/save/restore passed |
| Localization (`en-US`, `ru-RU`), Themes, macOS `.app` & Windows packaging | `crates/studio`, `packaging/` | `crate-verified` | Signed macOS `Bloody-OBS.app` = 2.61 MB verified |
