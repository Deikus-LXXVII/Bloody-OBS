# Bloody-OBS 1:1 OBS Studio 33.0.1 Feature Verification Map

Authoritative checklist of every OBS Studio 33.0.1 feature row, its Bloody-OBS implementation location, current status, and live hardware verification evidence on macOS (M3 Pro) and Windows 11 (RTX 5080 Desktop Session 1).

Status legend:
- `verified`: implemented, wired into `bobs.app` or native host, and verified by live test or hardware run on macOS and/or Windows.
- `partial-wired`: implemented and verified in crate/backend, with an explicit remaining GUI form, upstream engine limit, or platform restriction noted.
- `crate-verified`: implemented and unit-tested in pure Blood crate, not yet exposed as a live OS window in `bobs.app`.
- `missing`: not implemented.

## 1. Core engine and scene graph

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Base/output canvas, integer & fractional FPS, PLL clock | `crates/engine`, `host/` | `verified` | 5-run 3600-tick jitter p99: macOS `0.026 ms`, Windows RTX 5080 `0.480 ms` (limit `<= 1.0 ms`), `0` missed ticks |
| Zero-copy preview display underlay | `crates/shell`, `host/native/{macos,windows}` | `verified` | macOS Metal underlay + Windows child DXGI swapchain, `readback_bytes == 0` |
| Scenes, source list, order, visibility, lock | `crates/doc`, `crates/shell`, `app/` | `verified` | Live `bobs.shell` + `bobs.app` + obs-websocket v5 |
| OBS Transforms (pos, scale, rot, align, flip, crop, bounds) | `crates/doc`, `crates/compose`, `crates/shell` | `verified` | Matches OBS transform model; live Transform Inspector in `bobs.shell` |
| Preview editing (drag, 8 grips, 10px snapping, zoom, lock) | `crates/shell`, `app/` | `verified` | 68/68 `bobs.shell` tests; drag, 8 handles, edge/center snapping, lock guards |
| Shared source references, copy/paste (ref or duplicate) | `crates/doc`, `crates/shell` | `verified` | Verified in `bobs.doc` + `bobs.shell` |
| Downscale filters (bilinear, area, bicubic, Lanczos) | `crates/fx`, `host/` | `verified` | Compiled to Metal & HLSL SM5, GPU-verified `<= 1/255` vs CPU reference |
| Nested scenes and groups | `crates/doc`, `crates/compose`, `app/` | `verified` | Group visibility, nested transform composition, recursive active-source tracking in `bobs.app` |
| Per-item scale filtering and blend modes (sRGB off) | `crates/compose`, `host/` | `verified` | All 7 blend modes aligned and verified on Metal and D3D11 |
| Deinterlacing modes | `crates/fx`, `host/` | `verified` | Code 27 GPU-verified on Metal and D3D11 |
| Undo / redo stack (128 levels) | `crates/doc`, `crates/shell` | `verified` | Covers all scene/item/transform/filter/transition mutations |
| Studio Mode, T-bar, quick transitions | `crates/compose`, `crates/shell` | `verified` | Dual preview/program + T-bar scrub + explicit Cut un-overridden (`Fix-R23`) |
| Color formats (NV12/BGRA, 601/709/2100, HDR Tone Map; P010 10-bit encode) | `crates/fx`, `host/` | `partial-wired` | NV12/BGRA zero-copy + HDR Tone Mapping filter GPU-verified; native 10-bit P010 HW encode pending |
| Projectors (source/scene/preview/program) & Multiview | `crates/compose`, `app/` | `crate-verified` | Full filter-chain warm plans with `0` heap allocs in `bobs.compose`; multi-OS-window spawning in `app/` pending |
| Multi-canvas (16:9 + 9:16 vertical + custom) | `crates/studio`, `app/` | `partial-wired` | `bobs.studio` + `ControlRuntime` linked scene switching verified; dedicated GUI canvas dock pending |

## 2. Sources

| Feature | Platform | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|---|
| Display capture (SCK / DXGI+WGC) | both | `host/` | `verified` | Live macOS M3 Pro + Windows RTX 5080, `readback_bytes == 0` |
| Window capture (SCK / WGC+BitBlt) | both | `host/` | `verified` | Live window capture verified on macOS M3 Pro & Windows RTX 5080 |
| Application capture | both | `host/` | `verified` | macOS SCK app capture & Windows WGC app capture verified |
| Game Capture (Windows) | Windows | `host/native/windows` | `partial-wired` | Windows WGC app/window capture verified on RTX 5080 (zero anti-cheat hook risk); DLL injection D3D/Vulkan hook not implemented |
| Video Capture Device (camera / capture card) | both | `host/` | `verified` | Live AVFoundation (macOS) + Media Foundation (Windows) verified |
| Image source (PNG/JPEG/WebP/GIF) | both | `host/`, `app/` | `verified` | Native ImageIO (macOS) & WIC (Windows) GPU texture upload + `bobs.app` wiring verified |
| Image Slide Show | both | `crates/studio`, `app/` | `partial-wired` | `bobs.studio` + `ControlRuntime` timed advance wired & tested; GUI playlist editor pending |
| Color Source | both | `crates/compose`, `host/` | `verified` | Solid RGBA quad verified on Metal & D3D11 |
| Browser Source (WebKit macOS / Servo 0.9.0 Win / Chrome fallback) | both | `host/`, `servo_bridge`, `chrome_bridge` | `verified` | Live 20-page overlay suite, `0` crashes across all 4 engines: macOS WebKit `20/20`, macOS Brave 158 CDP (`638 KB` bridge) `20/20`, Windows WebView2 `20/20`, Windows real Servo 0.9.0 RTX 5080 `19/20` (`03-svg-ticker` inline `<svg>` is an upstream Servo 0.9.0 limitation) |
| Browser full (audio reroute, Interact, custom CSS, `window.obsstudio`, watchdog) | both | `host/`, `crates/engine` | `verified` | Live mouse/key input, CSS injection, passive audio port, crash watchdog verified |
| Audio input & output capture + global devices | both | `host/`, `crates/doc` | `verified` | Live CoreAudio/SCK (macOS) + WASAPI capture/loopback (Windows) verified |
| Application Audio Capture | both | `host/` | `verified` | macOS SCK + Windows 11 WASAPI process loopback verified |
| Text source (CoreText macOS / DirectWrite Win, outline/shadow/file/chat-log) | both | `host/`, `app/` | `verified` | Live rendered + UTF-8/FIFO/rollback hardened on M3 Pro & RTX 5080 + wired in `bobs.app` |
| Media Source (HW decode zero-readback, loop, speed, controls) | both | `host/`, `app/` | `verified` | macOS AVFoundation/VideoToolbox + Windows MF D3D11 HW decode verified (`readback_bytes == 0`) + wired in `bobs.app` |
| Syphon / VLC / DeckLink / AJA (optional third-party plugins) | both | `crates/studio`, `host/`, `plugins/` | `partial-wired` | C Plugin ABI SDK (`bloody_plugin.h`) + dynamic `.dylib`/`.dll` loading verified; third-party vendor bridges external |

## 3. Video filters

| Filter | Code | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|---|
| Color Correction | 16 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255`; live `bobs.app` GPU pass verified `readback_bytes == 0` |
| Chroma Key | 17 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Luma Key | 18 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Crop / Pad | 19 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Sharpen | 20 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255`, UV-clamped scratch bounds (`Fix-R3`) |
| Apply LUT (`.cube` 3D) | 21 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Color Key | 22 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Scroll | 23 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Image Mask / Blend | 24 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Scaling / Aspect Ratio | 25 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255`, UV-clamped scratch bounds |
| HDR Tone Mapping | 26 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255` + `bobs.app` `effect_handles` binding |
| Deinterlace | 27 | `crates/fx`, `host/`, `app/` | `verified` | Metal + HLSL SM5 GPU-verified `<= 1/255`, UV-clamped scratch bounds |
| Uber-shader point-filter fusion | fused | `crates/fx`, `host/` | `verified` | `fuse_point_effects` Metal + D3D11 GPU-verified `<= 1/255` + `fxc` compiled |
| Render Delay & Async Video Delay | ring | `crates/engine` | `crate-verified` | `RenderDelayRing` + `AsyncVideoDelay` (17 tests in `bobs.engine`) |

## 4. Audio mixer and filters

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| 6 mix tracks, per-source volume/mute/balance/mono/signed sync | `crates/mix` | `verified` | 5-run audio quantum p99: macOS `0.211 ms`, Windows `0.192 ms`, `0` allocs, `0` xruns |
| Peak, peak-hold, magnitude, clip, EBU R128 LUFS / True-Peak meters | `crates/mix`, `app/` | `verified` | ARM64 Acquire/Release seqlock + live UI meter feed |
| Monitoring bus (`Off`/`MonitorOnly`/`MonitorAndOutput`) + duplicate prevention | `crates/mix`, `host/` | `verified` | CoreAudio (macOS) & WASAPI (Windows) monitor playback verified |
| Gain, Invert Polarity, Noise Gate, Compressor+Sidechain, Limiter, Expander, Upward Compressor, 3-Band EQ | `crates/mix` | `verified` | Zero-alloc 48 kHz processing verified against independent reference calculations |
| Real-time Noise Suppression (480-sample spectral) | `crates/mix` | `verified` | 23-30 dB noise attenuation, <0.1 dB 1 kHz tone loss, `0` allocs |
| Push-to-Talk / Push-to-Mute with hold delay | `crates/mix`, `crates/ctl` | `verified` | Click-free ramp + hold release verified |
| Surround layouts up to 7.1 | `crates/mix` | `verified` | ITU-R BS.775 / OBS rematrix coefficients verified |
| Native audio plugin hosting (macOS AudioUnit + C Plugin ABI `.dylib`/`.dll`) | `host/`, `plugins/` | `verified` | ASan/UBSan/TSan dynamic C plugin + macOS AudioUnit + Windows file-ID-dedup DLL host verified; VST2/VST3 bridge external |

## 5. Transitions

| Transition | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Cut, Fade | `crates/compose`, `host/`, `app/` | `verified` | Live scene switch & Studio Mode |
| Swipe, Slide, Fade to Color, Luma Wipe, Stinger | `crates/compose`, `host/`, `crates/shell` | `verified` | Unified Metal/D3D11 transforms, T-bar scrubbing, `0` warm allocs |
| Per-scene Transition Override & per-item Show/Hide transitions | `crates/doc`, `crates/compose` | `verified` | Smooth mid-flight reversal, unviewed-scene skip, explicit Cut un-overridden (`Fix-R23`) |

## 6. Encoders, outputs and streaming

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| VideoToolbox H.264, HEVC & ProRes (macOS, zero readback) | `host/native/macos`, `app/` | `verified` | 10-min 1080p60 Hybrid MP4 soak: `36,000/36,000` frames (`0` drops), `readback_bytes == 0`, GPU p50/p99 `0.310/0.316 ms`, `11.5%` of 1 core, `ffmpeg -v error` exit `0`; ProRes 10 packets verified |
| NVENC H.264, HEVC & AV1 (Windows RTX 5080, zero readback) | `host/native/windows`, `app/` | `verified` | 1080p60 Hybrid 300f (`gpu p50 0.266 ms`) + MKV 120f + H.264/HEVC/AV1 decoded on RTX 5080, `readback_bytes == 0` |
| AAC audio encode + `edts`/`elst` A/V priming sync | `host/`, `crates/mux`, `app/` | `verified` | macOS `0.146 ms` A/V offset, Windows `0.0 ms` A/V offset (`<= 20 ms` gate) |
| fMP4, Hybrid MP4 (pause/split/chapters), MKV, FLV, HLS + pure-Blood Media Remuxer (`--remux`) | `crates/mux`, `app/` | `verified` | 25/25 `ffmpeg`-decoded mux outputs + live MKV -> MP4 `--remux` verified on macOS & Windows |
| Live RTMP / RTMPS (OS TLS), Enhanced RTMP v2, auto-reconnect, Dynamic Bitrate | `crates/net`, `crates/mux`, `app/` | `verified` | Loopback RTMP/RTMPS + `DynamicBitrate` feedback verified (note: reconnect dial currently blocks poll loop) |
| WHIP (HTTP/SDP) + SRT (v1.5) + RIST (Simple/Main) | `crates/net`, `app/` | `partial-wired` | Loopback WHIP, SRT (OBS microsecond latency, rate-limited NAK) and RIST (Simple/Main + NAT RTCP) verified on both OSes; SRT encryption passphrase explicitly refused until AEAD is added |
| Disk-backed Replay Buffer (<2 MB RAM index) | `crates/engine`, `app/` | `verified` | Live `bobs.app` WS replay save decoded cleanly by `ffmpeg` |
| Virtual Camera (macOS triple-buffered `0600` atomic / Windows user-only DACL seqlock) | `host/`, `app/` | `verified` | Verified on M3 Pro & RTX 5080 + exposed in `bobs.app`; macOS CMIO System Extension packaging awaits Apple Developer Team ID |
| Program & Source Screenshots (PNG) | `app/` (`pkg/image`) | `verified` | `--screenshot` and obs-websocket PNG output verified |
| OBS `services.json` streaming presets + Stream Delay FIFO | `crates/mux`, `crates/studio` | `verified` | 76 OBS presets / 368 servers parsed; stream delay FIFO verified |

## 7. Workflow, automation and extensibility

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Lxxvii GPU UI (scenes, sources, mixer, transitions, controls, settings, stats) | `crates/shell`, `app/` | `verified` | Dark basalt/marble/porphyry cut-stone UI, zero checkboxes/radios/`ui.kit`; macOS idle CPU `0.055%` vs OBS `7.131%` (`130x` lower), launch `306 ms` vs `4,088 ms` (`13.4x` faster), `phys_footprint` `72.8 MB` vs `289.7 MB` (`4.0x` less) |
| Docks (float/lock/reset), Actions context menu, Custom Browser Docks | `crates/shell` | `verified` | 68/68 `bobs.shell` tests |
| Profiles, Scene Collections JSON, real OBS Studio 33 importer | `crates/doc`, `app/` | `verified` | Imported all 4 real macOS OBS Studio 33 collections cleanly |
| Auto-Configuration Wizard, Safe Mode, Crash Reports, Missing Files check | `crates/studio`, `app/` | `verified` | Dirty-exit Safe Mode, secret-scrubbed crash journal, `--autoconfig`, missing-file relink verified |
| OS Global Hotkeys (macOS Carbon + Windows `RegisterHotKey`) | `host/`, `crates/ctl` | `verified` | `EV_HOTKEY = 9`; live `SendInput` verified on Windows RTX 5080, Carbon registration verified on M3 Pro |
| `obs-websocket` v5 live TCP/WS server (120 requests, auth, events, batches) | `crates/ctl`, `crates/net`, `app/` | `verified` | Live windowed `bobs.app` control over TCP/WS verified (record/pause/chapter/replay/scene switch) |
| Sandboxed `obslua` Lua 5.1 (`--script`) + live `obspython` Python 3 (`--py-script`) | `crates/script`, `crates/pyhost`, `app/` | `verified` | Both verified live on macOS & Windows (`18/18` `pyhost` on both OSes, `43/43` `app`) |
| Automatic Scene Switcher & Output Timer | `crates/ctl`, `app/` | `partial-wired` | `bobs.ctl` + `ControlRuntime` verified; desktop loop currently passes empty `active_window` title and GUI rule/timer forms are pending |
| Small C Plugin ABI & Plugin Manager | `crates/studio`, `host/`, `plugins/` | `verified` | `bloody_plugin.h` + `example_gain` ASan/UBSan/TSan verified on macOS & RTX 5080 |
| Localization (`en-US`, `ru-RU`), Signed macOS `.app` & Windows Portable Packaging | `crates/studio`, `packaging/` | `verified` | Signed macOS `Bloody-OBS.app` = `5.96 MB` vs OBS `504.1 MB` (`84.5x` smaller); Windows base = `6.36 MB` (`2.99 MB` zip, `90.5x` smaller) and with real Servo 0.9.0 = `114.4 MB` (`44.2 MB` zip, `5.0x` smaller) vs OBS `575.4 MB` |
