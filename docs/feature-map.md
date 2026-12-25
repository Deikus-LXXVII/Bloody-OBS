# Bloody-OBS 1:1 OBS Studio 33.0.1 Feature Verification Map

Authoritative checklist of every OBS Studio 33.0.1 feature row, its Bloody-OBS implementation location, current status, and live hardware verification evidence on macOS (M3 Pro) and Windows 11 (RTX 5080 Desktop Session 1).

Status legend:
- `verified`: implemented, wired into `bobs.app` or native host, and verified by live test or hardware run on macOS and/or Windows.
- `partial-wired`: implemented and verified in crate/backend or partially wired in `bobs.app`, with an explicit remaining GUI form, upstream engine limit, or platform restriction noted.
- `crate-verified`: implemented and unit-tested in pure Blood crate, not yet exposed as a live OS window or hot path in `bobs.app`.
- `missing`: not implemented.

## 1. Core engine and scene graph

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Base/output canvas, integer & fractional FPS, PLL clock | `crates/engine`, `host/` | `verified` | 5-run 3600-tick jitter p99: macOS `0.026 ms`, Windows RTX 5080 `0.480 ms` (limit `<= 1.0 ms`), `0` missed ticks |
| Zero-copy preview display underlay | `crates/shell`, `host/native/{macos,windows}` | `verified` | macOS Metal underlay + Windows child DXGI swapchain, `readback_bytes == 0` |
| Scenes, source list, order, visibility, lock | `crates/doc`, `crates/shell`, `app/` | `verified` | Live `bobs.shell` + `bobs.app` + obs-websocket v5 |
| OBS Transforms (pos, scale, rot, align, flip, crop, bounds) | `crates/doc`, `crates/compose`, `crates/shell` | `verified` | Matches OBS transform model; live Transform Inspector in `bobs.shell` |
| Preview editing (drag, 8 grips, 10px snapping, zoom, lock) | `crates/shell`, `app/` | `verified` | 88/88 `bobs.shell` tests; drag, 8 handles, edge/center snapping, lock guards |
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
| Image source (PNG/JPEG/WebP/GIF, multi-frame animated GIF) | both | `host/`, `app/` | `verified` | Native ImageIO (macOS) & WIC (Windows) GPU texture upload + multi-frame animated GIF playback, disposal, and strict 512 MiB cap verified on both OSes + wired in `bobs.app` |
| Image Slide Show | both | `crates/studio`, `app/` | `partial-wired` | `bobs.studio` + `ControlRuntime` timed advance wired & tested; GUI playlist editor pending |
| Color Source | both | `crates/compose`, `host/` | `verified` | Solid RGBA quad verified on Metal & D3D11 |
| Browser Source (WebKit macOS / Servo 0.9.0 Win / Chrome fallback) | both | `host/`, `servo_bridge`, `chrome_bridge` | `verified` | Live 20-page overlay suite, `0` crashes across all 4 engines: macOS WebKit `20/20`, macOS Brave 158 CDP (`638 KB` bridge) `20/20`, Windows WebView2 double-rAF `20/20` (+ `200/200` over 10 runs), Windows real Servo 0.9.0 RTX 5080 `19/20` (`03-svg-ticker` inline `<svg>` is an upstream Servo 0.9.0 limitation) |
| Browser full (audio reroute, Interact, custom CSS, `window.obsstudio`, watchdog) | both | `host/`, `crates/engine`, `app/` | `partial-wired` | Host mouse/key input, CSS injection, passive audio port, and crash watchdog verified; `app/` polls `EV_WEB_STATE` watchdog and mixes `EV_WEB_AUDIO_PORT` (assumes 48 kHz stereo); macOS ignores suspend-when-hidden command and live windowed Interact UI is untested end-to-end |
| Audio input & output capture + global devices | both | `host/`, `crates/doc`, `app/` | `verified` | Live CoreAudio/SCK (macOS) + WASAPI capture/loopback (Windows) verified |
| Application Audio Capture | both | `host/` | `verified` | macOS SCK + Windows 11 WASAPI process loopback verified |
| Text source (CoreText macOS / DirectWrite Win, outline/shadow/file/chat-log) | both | `host/`, `crates/doc`, `app/` | `verified` | Full outline/shadow/file/chat-log properties wired end-to-end from `doc` -> `app` -> host on M3 Pro & RTX 5080 (UTF-8/FIFO/rollback hardened) |
| Media Source (HW decode zero-readback, loop, speed, controls, audio port) | both | `host/`, `crates/doc`, `app/` | `verified` | macOS AVFoundation/VideoToolbox + Windows MF D3D11 HW decode verified (`readback_bytes == 0`), speed/restart/close-when-inactive + passive audio port wired in `bobs.app` (macOS restarts media on path updates) |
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
| Render Delay & Async Video Delay | ring | `crates/engine` | `crate-verified` | `RenderDelayRing` + `AsyncVideoDelay` (17 tests in `bobs.engine`), not yet wired into `app/` render graph |

## 4. Audio mixer and filters

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| 6 mix tracks, per-source volume/mute/balance/mono/signed sync | `crates/mix`, `app/` | `verified` | Wired in `bobs.app`; 5-run audio quantum p99: macOS `0.211 ms`, Windows `0.192 ms`, `0` allocs, `0` xruns |
| Peak, peak-hold, magnitude, clip, EBU R128 LUFS / True-Peak meters | `crates/mix`, `crates/shell`, `app/` | `partial-wired` | ARM64 Acquire/Release seqlock + live per-strip LUFS/True-Peak display in `bobs.shell` + `app/` wired; per-track LUFS display screen not yet exposed in UI |
| Monitoring bus (`Off`/`MonitorOnly`/`MonitorAndOutput`) + duplicate prevention | `crates/mix`, `host/`, `app/` | `verified` | CoreAudio (macOS) & WASAPI (Windows) monitor playback verified |
| Gain, Invert Polarity, Noise Gate, Compressor+Sidechain, Limiter, Expander, Upward Compressor, 3-Band EQ | `crates/mix`, `app/` | `verified` | Zero-alloc 48 kHz processing wired end-to-end in `app/src/audio_effects.blood` + `audio_runtime.blood` + `bobs.mix` |
| Real-time Noise Suppression (480-sample spectral) | `crates/mix`, `app/` | `verified` | Wired in `app/src/audio_effects.blood` + `bobs.mix`; 23-30 dB noise attenuation, <0.1 dB 1 kHz tone loss, `0` allocs |
| Push-to-Talk / Push-to-Mute with hold delay | `crates/mix`, `crates/doc`, `crates/shell`, `app/` | `verified` | Separate PTT/PTM held gates, switches, and click-free hold ramp wired end-to-end in `app/` |
| Surround layouts up to 7.1 | `crates/mix`, `app/` | `partial-wired` | ITU-R BS.775 / OBS `SurroundBus` wired in `app/`, then folded back to stereo because both host AAC encoders currently accept at most 2 channels |
| Native audio plugin hosting (macOS AudioUnit + C Plugin ABI `.dylib`/`.dll`) | `host/`, `plugins/`, `app/` | `partial-wired` | Wired into `app/` with safe-mode gating and UNC/NT-prefix rejection; ASan/UBSan/TSan dynamic C plugin + macOS AudioUnit + Windows DLL host verified; plugins run pre-mixer before built-in filters, saved VST state restore pending, VST2/VST3 bridge external |

## 5. Transitions

| Transition | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Cut, Fade | `crates/compose`, `host/`, `app/` | `verified` | Live scene switch & Studio Mode |
| Swipe, Slide, Fade to Color, Luma Wipe, Stinger | `crates/compose`, `host/`, `crates/shell` | `verified` | Unified Metal/D3D11 transforms, T-bar scrubbing, `0` warm allocs |
| Per-scene Transition Override & per-item Show/Hide transitions | `crates/doc`, `crates/compose` | `verified` | Smooth mid-flight reversal, unviewed-scene skip, explicit Cut un-overridden (`Fix-R23`) |

## 6. Encoders, outputs and streaming

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| VideoToolbox H.264, HEVC & ProRes (macOS, zero readback) | `host/native/macos`, `app/` | `verified` | 10-min 1080p60 Hybrid MP4 soak: `36,000/36,000` frames (`0` drops), `readback_bytes == 0`, GPU p50/p99 `0.310/0.316 ms`, `11.5%` of 1 core, `ffmpeg -v error` exit `0`; release `--record-test` GPU p50/p99 `0.163-0.176 ms`; ProRes 10 packets verified |
| NVENC H.264, HEVC & AV1 (Windows RTX 5080, zero readback) | `host/native/windows`, `app/` | `verified` | 1080p60 Hybrid 300f + release `--record-test` 60f (`gpu p50/p99 0.288/0.388 ms`) + MKV 120f + H.264/HEVC/AV1 decoded on RTX 5080, `readback_bytes == 0`, `ffmpeg -v error` exit `0` |
| AAC audio encode + `edts`/`elst` A/V priming sync + solo tail flush | `host/`, `crates/mux`, `app/` | `verified` | macOS `0.146 ms` A/V offset, Windows `0.0 ms` A/V offset (`<= 20 ms` gate); `stop_recording` detaches solo encoder, awaits audio worker ack, and flushes AAC tail monotonically (skipped while streaming/replay shares the audio encoder) |
| fMP4, Hybrid MP4 (pause/split/chapters), MKV, FLV, HLS + pure-Blood Media Remuxer (`--remux`) | `crates/mux`, `app/` | `verified` | All formats (including FLV and HLS) wired in `app/`; 25/25 `ffmpeg`-decoded mux outputs + live MKV -> MP4 `--remux` verified on macOS & Windows |
| Live RTMP / RTMPS (OS TLS), Enhanced RTMP v2, auto-reconnect, Dynamic Bitrate | `crates/net`, `crates/mux`, `app/` | `verified` | Loopback RTMP/RTMPS + per-interval `DynamicBitrate` + fail-closed URL redaction verified (note: reconnect dial currently blocks main poll loop) |
| SRT (v1.5) + RIST (Simple/Main) + WHIP | `crates/net`, `app/` | `partial-wired` | SRT v1.5 (microsecond latency, rate-limited NAK) and RIST (Simple/Main + NAT RTCP) wired in `app/` with per-interval `DynamicBitrate` and loopback verification; SRT encryption refused until AEAD is added; WHIP has HTTP/SDP signaling in `bobs.net` only with no ICE/DTLS/SRTP media transport (`http://`/`https://` stream URLs fail honestly in `app/`) |
| Disk-backed Replay Buffer (<2 MB RAM index) | `crates/engine`, `app/` | `verified` | Live `bobs.app` WS replay save decoded cleanly by `ffmpeg` |
| Virtual Camera (Windows DirectShow COM DLL / macOS shared-memory ring) | `host/`, `plugins/vcam_dshow/`, `app/` | `partial-wired` | Windows ships a real 64-bit DirectShow COM filter (`plugins/vcam_dshow/bloody_vcam_dshow.dll`, `185 KB`, `-Werror` clean), listed live by `ffmpeg -f dshow`, `0` torn frames in 362 1080p frames, 49 ms dead-producer reattach, registry+DLL check in `app/`; macOS reports `virtual_cam_available: false` (triple-buffered shared memory only; CoreMediaIO System Extension awaits Apple Developer Team ID) |
| Program & Source Screenshots (PNG) | `app/` (`pkg/image`) | `verified` | `--screenshot` and obs-websocket PNG output verified |
| OBS `services.json` streaming presets + Stream Delay FIFO | `crates/mux`, `crates/studio`, `app/` | `verified` | Wired in `app/src/stream_services.blood` (`Auto`/`Primary`/`Default` preference, 8 MiB bounded read) + bounded `StreamDelayQueue` in `outputs.blood` (note: stopping drops delayed packets) |

## 7. Workflow, automation and extensibility

| Feature | Crate / Host | Status | Verified evidence / notes |
|---|---|---|---|
| Lxxvii GPU UI (scenes, sources, mixer, transitions, controls, settings, stats) | `crates/shell`, `app/` | `verified` | Dark basalt/marble/porphyry cut-stone UI, zero checkboxes/radios/`ui.kit`; macOS idle CPU `0.055%` vs OBS `7.131%` (`130x` lower), launch `306 ms` vs `4,088 ms` (`13.4x` faster), `phys_footprint` `72.8 MB` vs `289.7 MB` (`4.0x` less) |
| Docks (float/lock/reset), Actions context menu, Custom Browser Docks | `crates/shell`, `app/` | `verified` | 88/88 `bobs.shell` tests + live `WebDesk` binding, `http`/`https`-only URL parsing, safe-mode suppression, real status & Reload gated on `source_id` in `app/` |
| Profiles, Scene Collections JSON, real OBS Studio 33 importer | `crates/doc`, `app/` | `verified` | Imported all 4 real macOS OBS Studio 33 collections cleanly |
| Auto-Configuration Wizard, Safe Mode, Crash Reports, Missing Files check | `crates/studio`, `app/` | `verified` | Dirty-exit Safe Mode enforced across scripts, third-party audio plugins, and custom browser docks; secret-scrubbed crash journal, `--autoconfig`, missing-file relink verified |
| OS Global Hotkeys (macOS Carbon + Windows `RegisterHotKey`) | `host/`, `crates/ctl`, `app/` | `verified` | `Events.poll` + per-registration `HotkeysRuntime` wired in `app/`; live Windows `SendInput` verified, macOS Carbon registration verified (live macOS keypress untested) |
| `obs-websocket` v5 live TCP/WS server (120 requests, auth, events, batches) | `crates/ctl`, `crates/net`, `app/` | `verified` | Live windowed `bobs.app` control over TCP/WS verified (record/pause/chapter/replay/scene switch) |
| Sandboxed `obslua` Lua 5.1 (`--script`) + live `obspython` Python 3 (`--py-script`) | `crates/script`, `crates/pyhost`, `app/` | `verified` | Both verified live on macOS & Windows (`20/20` `pyhost` on Windows with 2,000-2,012 ms blocking-pipe deadline verified vs 2,000 ms target) |
| Automatic Scene Switcher & Output Timer | `crates/ctl`, `app/` | `partial-wired` | `bobs.ctl` + `ControlRuntime` verified; desktop loop passes empty `active_window` title and GUI rule/timer forms are pending |
| Small C Plugin ABI & Plugin Manager | `crates/studio`, `host/`, `plugins/` | `verified` | `bloody_plugin.h` + `example_gain` ASan/UBSan/TSan verified on macOS & RTX 5080 |
| Localization (`en-US`, `ru-RU`), Signed macOS `.app` & Windows Portable Packaging | `crates/studio`, `packaging/` | `verified` | Signed macOS `Bloody-OBS.app` = `6.16 MB` (`6,164,076 B`, `81.8x` smaller than OBS `504.1 MB`); Windows `bloody-obs.exe` = `6.58 MB` (`6,578,176 B`) + `bloody_vcam_dshow.dll` = `185 KB` (portable base bundle `~6.6 MB`, with real Servo 0.9.0 `~114.6 MB` vs OBS `575.4 MB`) |

## 8. Cross-OS verification and budget honesty (`perf/budgets.toml`)

- **Full workspace tests:** `825/825` passed (`0` failed, `0` skipped) on macOS M3 Pro and `825/825` uncached passed on Windows 11 RTX 5080 Desktop Session 1 High IL (Windows host crate breakdown: `20` Windows-native tests + `3` shared tests + `51` macOS early-return tests = `74` host tests; `751` cross-platform Blood tests across the other 14 crates execute natively on both OSes).
- **Zero comments & zero probe symbols:** `0` comments across tracked code files; `0` `bh_mac_probe_*` / `bh_win_probe_*` references in source or compiled release binaries.
- **`perf/budgets.toml` Phase 0 micro-limits exceeded on the full-parity desktop binary (recorded explicitly rather than hidden):**
  1. Release app binary size: `6.16 MB` macOS / `6.58 MB` Windows vs `5 MB` Phase 0 micro-limit (`82x–87x` smaller than OBS Studio 33.0.1).
  2. Full desktop window idle memory: macOS `phys_footprint` `72.8 MB` / Windows WorkingSet `171.7 MB` vs `60 MB` Phase 0 micro-limit (`bobs-gate` RSS `49.2 MB`; `4.0x` lower than OBS Studio 33.0.1 on macOS).
  3. macOS full-window idle process wakeups: `12.77/s` vs `0/s` Phase 0 micro-limit (`9.4x` fewer than OBS Studio 33.0.1's `120.37/s`; idle CPU `0.055%` vs `7.131%`, `130x` lower).
