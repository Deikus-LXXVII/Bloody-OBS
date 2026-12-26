# Bloody-OBS core architecture blueprint

Shape B wins: Blood plans each frame as plain data, the native host executes it on the GPU, and the preview is a native layer under the UI. I compiled and ran the hot-path core (ids, ABI structs, services, FFI bridge, state machines, threaded render loop) in a scratch workspace outside the repo. `blood check`, `blood test` (6/6) and `blood build` passed, and the binary ran. Nothing ran on Windows, and no real GPU, capture, audio or browser code exists yet.

I did not modify the repo. An untracked `docs/` folder appeared during my run; I did not create it. The scratch workspace is deleted. `blood pkg add ui` left the `ui` and `abi` v0.0.22 sources in the shared cache `~/.cache/blood/pkgs`.

## 0. Facts that constrain the design

**Measured (blood 0.0.22, macOS arm64):**
- M1. Blood → `extern service` → C stub → Blood works. The probe binary is 419 KB with the thread pool linked.
- M2. A warm render tick (latch, plan, submit) makes 0 heap allocations (`std.perf.heap_allocs()` flat in a test).
- M3. A forked render loop (`scope` + `fork` on `std.tasks.PoolTasks`) receives snapshots through `std.sync.Channel` and calls the host. This needs `shareable extern service`, `shareable service`, and `caps: [.Scheduler]` in the app.
- M4. `c_sources` and `include_dirs` must stay inside their package. `../../include` is refused. Therefore `include/` and `native/` live inside the host package.
- M5. `main` can `provide` an extern service only if its `Dep` has `allow_ffi: true`. This also applies to workspace members.
- M6. `@derive(abi.C)` emits `typedef struct Name` with the Blood struct name and `_Static_assert` on size and offsets. Therefore the ABI structs carry the `Bh` prefix in Blood.
- M7. Syntax: single-line enum variants need commas, `Channel` is `std.sync.Channel`, and layer `let` names share a namespace with op names.

**Read in code (`pkg/ui` v0.0.22 source and `pkg.sig`):**
- R1. macOS: `ui.Window.bind_external(slot, .Surface | .PixelBuffer | .MetalTexture, object, premultiplied)` binds an IOSurface with zero copy (`mac/metal_mac.m:1947`). A `.MetalTexture` must come from the UI's own `MTLDevice`.
- R2. Windows: the only external path is `upload_external` (CPU pixels, `win/d3d12_win.c:1776`). There is no shared-handle bind and no HWND accessor. The UI uses a DirectComposition target with `topmost = TRUE` and a premultiplied-alpha swapchain (`win/shell_win.c:1714`, `win/d3d12_win.c:786`).
- R3. macOS exports `blood_mac_nswindow(host)` and `blood_mac_set_post_pass` (`mac/shell_mac.m:4758`). The UI Metal layer is non-opaque (`mac/metal_mac.m:5335`).
- R4. `pkg/ui` is retained. It presents only when invalidated, and its display link pauses when idle.
- R5. `pkg/gpu`: `service gpu.Gpu` has only the `Gpu.Sim` layer. `TextureFormat` has no NV12, P010, R16 or RG8Unorm. There is no texture import and no sampler object.
- R6. `pkg/shader`: WGSL to MSL (`Shader.msl`), CPU reference render (`Shader.render_cpu`), parameter schema. No HLSL output.
- R7. `pkg/audio`: DSP blocks only (`MonoResampler`, `KWeightHopMeter`, `measure_lufs`, limiter). `audio.Ring` is single-thread. No device IO.
- R8. `pkg/http` has a WebSocket frame codec and upgrade writer. `pkg/lua` is a Lua 5.1 sandbox with `Host.call`. `pkg/color` parses `.cube` LUTs.
- R9. Blood has no API for a dedicated OS thread. It has pool tasks only.

**Guesses that Phase 0 must prove:**
- G1. A native layer under a transparent UI hole shows through on both platforms.
- G2. WKWebView can deliver 60 fps IOSurface frames off-screen.
- G3. `std.sync.Channel` `try_send`/`try_recv` are short and allocation-free.
- G4. `c_sources` accepts C++.
- G5. Servo exports a shareable GPU surface on Windows.

## 1. Two shapes

### Shape A: Blood-driven GPU, UI-composited preview
- **UI and video:** The compositor renders the canvas into an IOSurface. The UI binds it with `bind_external` and draws it with `v.image(ui.ImageId.external(slot))`. The UI thread presents every video frame.
- **GPU work:** The Blood render thread calls fine-grained `gpu.Gpu` ops through new `Gpu.Live` layers. Conversion and scaling are more `gpu` passes. A host call gives the final texture to the encoder.
- **Concurrency:** UI and render share the scene behind `Shared<Mutex<Scene>>`.
- **Cost:**
  - It needs forks of `pkg/gpu` (R5) and of the Windows `pkg/ui` host (R2). Without the fork, the Windows preview is a CPU upload.
  - It makes about 10 FFI calls per source per frame.
  - Preview pacing depends on the UI thread, so the UI cannot sleep while the preview runs.
  - The mutex is the libobs contention pattern again.
- **Benefit:** One abstraction, `Gpu.Sim` tape tests, and trivial UI overlays.

### Shape B: frame-plan kernel, native executor, native preview underlay
- **UI and video:**
  - The host owns a preview surface under the UI layer. On macOS this is a `CAMetalLayer` inserted through `blood_mac_nswindow`. On Windows this is a child HWND with a flip-model swapchain under the UI DirectComposition tree.
  - The UI draws a transparent hole and sends its rectangle with `bh_preview_place`.
  - The render thread presents the preview. The UI thread sleeps when the UI does not change (R4).
  - Selection handles and menus draw above the video because the UI layer is above.
- **GPU work:** Each tick, Blood builds one plain-data `FramePlan` (passes, draw items, uniform bytes) and sends it with one FFI call, `bh_gfx_submit`. The host runs one command buffer:
  1. Sample the source textures (BGRA, biplanar YUV, HDR).
  2. Run the filter chains.
  3. Composite the canvas.
  4. For each output, scale and convert RGB to NV12 or P010 directly into an encoder-owned surface (`VTCompressionSession` pixel-buffer pool; NVENC, AMF or QSV registered D3D11 texture).
  5. Draw the preview pass.
  - The GPU completion handler gives the surface to the hardware encoder. No CPU touches pixels.
  - Exception: a software encoder (x264) needs CPU NV12. The host maps that one encoder surface. The counter `readback_bytes` reports it.
- **Concurrency (no shared mutable state):**

| Thread | Language | Owns | Wakes on |
|---|---|---|---|
| T0 main/UI | Blood | `Document`, undo journal, `ui.Scene` | UI events, `Cmd` channel |
| T1 render | Blood pool task, promoted by `bh_thread_promote` | current snapshot, source runtime, transition, plan buffers | `bh_clock_wait` |
| T2 audio mix | Blood pool task, promoted | strips, DSP state, resamplers, meters | `bh_audio_wait` (480 frames, 10 ms) |
| T3 mux/net | Blood pool task | muxers, sockets, replay index | `bh_packets_wait` |
| T4 control | Blood pool task | WebSocket server, Lua VM, autosave | sockets |
| H* host | C/ObjC | device, capture, encoder, GPU callbacks | OS |
| W* browser | separate processes | web engines | host |

  - Host threads never call Blood. They write to host-owned lock-free structures: one texture mailbox per source (atomic exchange, latest wins), one SPSC PCM ring per audio port, one SPSC packet ring, one MPSC event ring.
  - `Cmd`: an MPSC `std.sync.Channel<Cmd>` into T0. UI, hotkeys, WebSocket, Lua and plugins all send `Cmd`. A pure reducer applies them.
  - `SceneSnapshot` T0 → T1 and `MixSnapshot` T0 → T2 use ownership rotation. Three preallocated snapshots circulate through a `fresh` and a `spare` channel. The reader keeps the newest and returns the others (compiled and tested: `latest_snapshot`). The UI never blocks; with no spare buffer it merges edits into the next publish.
  - If G3 fails, replace the channels with a host seqlock triple buffer over the same flat data. Only the `SnapshotLink` module changes.
  - Meters and stats T1/T2 → T0: `Atomic<u32>` arrays (`Vec.zeroed_atomic_u32`). The UI reads them at 30 Hz at most.
  - Time: every timestamp is host monotonic nanoseconds (`bh_now_ns`).

## 2. Winner: Shape B, trade-offs against OBS bottlenecks

The OBS column comes from my knowledge of libobs and the measured bundle sizes. I did not profile OBS in this run; Phase 0 measures the baseline.

| OBS bottleneck | Shape B answer | Price |
|---|---|---|
| CEF: 342 MB on disk, large multi-process RAM | WKWebView and WebView2 add 0 MB. Servo is a runtime-loaded library, absent from the macOS base. | Widget compatibility risk. Per-source `engine` fallback and a watchdog cover it. |
| Qt: about 60 MB | `pkg/ui`, compiled into the binary | `pkg/ui` is pre-alpha. Docks, tree lists and a colour picker must be built. |
| FFmpeg/x264: about 77 MB | Pure-Blood muxers (MP4, MKV, FLV, MPEG-TS, RTMP). Platform encoders and AAC. | We write the muxers. Media-file decode uses AVFoundation and Media Foundation. FFmpeg and x264 become an optional pack. |
| Render thread and UI contend on mutexes | Snapshots by ownership. Render never locks. | An edit shows one tick later (16.7 ms at most). |
| GPU readback and CPU convert before encode | Render into encoder surfaces | Per-vendor surface code in the host. |
| Every source renders every tick | Skip the submit when the plan and all source `seq` values are unchanged. The clock stops with no consumer. | Time-varying effects need an `animated` flag. |
| Sleep-based tick, async source jitter | `bh_clock_follow` phase-locks the tick to the primary capture source | One control loop to tune. |
| Audio tick of 1024 samples (21 ms) with locks | 480-sample quantum, SPSC rings, drift-compensating resampler, 0 allocations | 100 wakeups per second. |
| Preview is an extra render | Preview is one more `TargetPass` in the same command buffer | None. |
| Plugin ABI is libobs + Qt | Small C vtable ABI | No binary compatibility with OBS plugins (open decision 1). |

Rejected parts of Shape A, by evidence: the `pkg/gpu` command stream (R5), the UI-composited preview on Windows (R2), and the shared mutex. One part stays as a fallback: if G1 fails on macOS, the preview binds through `bind_external(.Surface)` (R1) or `blood_mac_set_post_pass` (R3).

**Windows graphics API:** use Direct3D 11 for the compositor first. WGC, DXGI duplication, Media Foundation, WebView2 capture, NVENC, AMF and QSV are all D3D11-native. The ABI uses opaque handles, so a D3D12 executor can replace it later.

**Shaders:** author every effect once in WGSL in `bobs.fx`.
- macOS uses `shader.Shader.msl()`.
- Windows uses build-time WGSL → HLSL → bytecode with a dev-only tool (R6).
- `Shader.render_cpu` is the reference for golden tests of every filter without a GPU.
- `shader.Schema` generates the filter property UI.

**Browser sources:** each engine implements one vtable (`BhWebEngine`, section 5). A browser source is a normal texture source plus an audio port.
- WebKit runs one worker per source group. This gives crash isolation and a per-source CoreAudio process tap.
- A watchdog restarts a dead worker with backoff. It does not change the engine without the user.

## 3. Workspace

```
workspace.blood
blood-lint.json                 allow large_copy_struct for BhDrawItem (104 bytes, lint advice measured)
perf/budgets.toml               gates, 25 % margin
crates/base      bobs.base      ids, Rational, Affine, enums
crates/hostabi   bobs.hostabi   @repr(C) ABI structs; source of the header
crates/doc       bobs.doc       Document, Cmd, reducer, JSON, OBS import
crates/fx        bobs.fx        WGSL effects, schemas, LUTs, CPU reference
crates/compose   bobs.compose   snapshot builder, frame planner, transitions, studio mode
crates/mix       bobs.mix       strips, filters, 6 track buses, meters, resampling
crates/mux       bobs.mux       MP4, MKV, FLV, MPEG-TS, RTMP, RTP packetizers
crates/ctl       bobs.ctl       obs-websocket v5 protocol, Lua API, hotkey map
crates/port      bobs.port      services (the seams) and their Sim layers
crates/engine    bobs.engine    thread loops, output and source state machines, SnapshotLink
crates/shell     bobs.shell     all views, Msg, Lxxvii theme
host/            bobs.host      extern service, Live layers, include/, native/
app/             bobs.app       main: provide, fork loops, run the UI
tools/genheader  bobs.genheader writes host/include/bloody_host.h from bobs.hostabi
tools/gate       bobs.gate      headless perf gate runner, JSON out
host/include/bloody_host.h
host/native/common/             rings, handle table, event ring (C)
host/native/macos/              gfx_metal.m capture_sck.m audio_coreaudio.m enc_vt.m web_wk.m preview_mac.m
host/native/windows/            gfx_d3d11.c capture_wgc.c audio_wasapi.c enc_nvenc.c enc_amf.c enc_qsv.c web_webview2.c preview_win.c
host/native/servo_bridge/       Rust cdylib, loaded at runtime, not linked
```

The kickoff asked for top-level `include/` and `native/`. M4 forbids that, so both live in `host/`.

**Dependency DAG (arrows point to dependencies):**
```
base <- hostabi <- port <- host (ffi)
base <- doc
base, hostabi, shader, color      <- fx
base, hostabi, doc, fx, timeline  <- compose
base, hostabi, doc, audio         <- mix
base, hostabi                     <- mux
base, doc, http, lua              <- ctl
base, doc, port, ui, ui.app, ui.desktop, ui.tokens <- shell
base, hostabi, doc, fx, compose, mix, mux, ctl, port <- engine
engine, shell, host               <- app
```

**FFI and capability rules (enforce with a CI test):**
1. `ffi:` appears in one manifest only: `host/package.blood`.
2. `allow_ffi: true` appears in two manifests only: `shell` (for `ui`, `ui.app`, `ui.desktop`) and `app` (for `bobs.host`).
3. `base`, `hostabi`, `doc`, `fx`, `compose`, `mix`, `mux`, `ctl`, `port` declare `caps: []`. The compiler then proves they do no IO.
4. `engine` declares `caps: [.Clock, .Fs, .Net, .Scheduler]` and has no FFI. It reaches the host only through `bobs.port` services.
5. `http` needs caps and grants. Run `blood pkg add http` and copy the printed lines; I did not verify them.

```blood
Workspace {
    members: ["crates/*", "host", "app", "tools/*"]
    toolchain: "0.0.22"
}
```

```blood
Package {
    name: "bobs.host"
    caps: []
    deps: [Dep { name: "bobs.base" }, Dep { name: "bobs.hostabi" }, Dep { name: "bobs.port" }]
    ffi: Ffi {
        symbols: ["bh_*"]
        common: Link { include_dirs: ["include", "native/common"] }
        macos: Link {
            c_sources: ["native/common/rings.c", "native/macos/host_mac.m", "native/macos/gfx_metal.m", "native/macos/capture_sck.m", "native/macos/audio_coreaudio.m", "native/macos/enc_vt.m", "native/macos/web_wk.m", "native/macos/preview_mac.m"]
            c_flags: ["-std=c23", "-fobjc-arc"]
            frameworks: ["AppKit", "Metal", "QuartzCore", "IOSurface", "CoreVideo", "CoreMedia", "ScreenCaptureKit", "AVFoundation", "CoreAudio", "AudioToolbox", "VideoToolbox", "WebKit"]
        }
        windows: Link {
            c_sources: ["native/common/rings.c", "native/windows/host_win.c", "native/windows/gfx_d3d11.c", "native/windows/capture_wgc.c", "native/windows/audio_wasapi.c", "native/windows/enc_nvenc.c", "native/windows/web_webview2.c", "native/windows/preview_win.c"]
            c_flags: ["-std=c23", "-DWIN32_LEAN_AND_MEAN", "-DNOMINMAX", "-DUNICODE", "-D_UNICODE", "-DCOBJMACROS"]
            libs: ["d3d11", "dxgi", "dcomp", "mfplat", "mfreadwrite", "mfuuid", "avrt", "ole32", "user32", "runtimeobject"]
        }
    }
}
```

```blood
Package {
    name: "bobs.app"
    entry: "bobs.app.main"
    caps: [.Stdio, .Scheduler, .Clock, .Fs, .Net]
    deps: [Dep { name: "bobs.engine" }, Dep { name: "bobs.shell" }, Dep { name: "bobs.port" }, Dep { name: "bobs.host", allow_ffi: true }]
}
```

The `ffi: Ffi { symbols, common, macos, windows }` form compiled with a one-file C stub. The framework and library lists are not built. The Windows host is plain C with `COBJMACROS`, as `pkg/ui` does it, until G4 is proven.

**Lxxvii theme in `bobs.shell`:** one `theme.blood` maps the tokens.
- Colours: basalt `#0b0a09` window, stone `#141311` panels, cut `#060605` wells (preview, meter troughs), raised `#1c1a17` controls, marble `#ebe5da` ink, porphyry `#9b2c3f` accent and `#c8435a` hover.
- Shape: radius 2.
- Controls: only `ui.kit.switch`, `segments`, `slider`, `select`, `button`. A CI step fails if `blood show --callers ui.kit.checkbox ui.kit.radio_group` lists a caller.
- The only dot is the live or recording status.

## 4. Core Blood types

Everything in this section compiled and passed tests in the probe, with two edits afterwards: the `Bh` prefix on the ABI structs (M6) and the removal of blank lines.

```blood
namespace bobs.base

@derive(Copy, Eq, Hash)
pub struct SourceId { pub raw: u32 }
@derive(Copy, Eq, Hash)
pub struct SceneId { pub raw: u32 }
@derive(Copy, Eq, Hash)
pub struct ItemId { pub raw: u32 }
@derive(Copy, Eq, Hash)
pub struct FilterId { pub raw: u32 }
@derive(Copy, Eq, Hash)
pub struct OutputId { pub raw: u32 }

@derive(Copy, Eq)
pub struct Rational { pub num: u32, pub den: u32 }

pub fn Rational.frame_ns(r: Rational, frame: u64) -> u64 {
    frame * 1_000_000_000 * r.den.to_u64() / r.num.to_u64()
}

@derive(Copy)
pub struct Affine { pub a: f32, pub b: f32, pub c: f32, pub d: f32, pub tx: f32, pub ty: f32 }

@derive(Copy, Eq)
pub enum BlendMode { Normal, Additive, Subtract, Screen, Multiply, Lighten, Darken }
@derive(Copy, Eq)
pub enum ScaleFilter { Point, Bilinear, Bicubic, Lanczos, Area }
@derive(Copy, Eq)
pub enum Engine { WebKit, Servo, Chrome }
@derive(Copy, Eq)
pub enum EngineChoice { Auto, WebKit, Servo, Chrome }
@derive(Copy, Eq)
pub enum Os { MacOs, Windows }

pub fn EngineChoice.resolve(choice: EngineChoice, os: Os, servo_installed: bool) -> Engine {
    match choice {
        .WebKit => if os == Os.MacOs { Engine.WebKit } else { Engine.Servo }
        .Servo => if servo_installed { Engine.Servo } else { EngineChoice.resolve(.Auto, os, false) }
        .Chrome => Engine.Chrome
        .Auto => match os {
            .MacOs => Engine.WebKit
            .Windows => if servo_installed { Engine.Servo } else { Engine.Chrome }
        }
    }
}
```

```blood
namespace bobs.hostabi

pub const ABI_VERSION: u32 = 1
pub const FRAME_PREMULTIPLIED: u32 = 1
pub const FRAME_FLIP_Y: u32 = 2
pub const FRAME_HDR: u32 = 4
pub const FRAME_OPAQUE: u32 = 8
pub const PASS_PRESENT: u32 = 1
pub const PASS_ENCODE: u32 = 2
pub const PASS_KEYFRAME: u32 = 4
pub const CONVERT_NONE: u32 = 0
pub const CONVERT_NV12: u32 = 1
pub const CONVERT_P010: u32 = 2
pub const CONVERT_I420: u32 = 3

@repr(C) @derive(abi.C, Copy)
pub struct BhTick {
    pub index: u64
    pub target_ns: u64
    pub woke_ns: u64
    pub missed: u32
    pub flags: u32
}

@repr(C) @derive(abi.C, Copy)
pub struct BhSourceFrame {
    pub source: u64
    pub texture: u64
    pub pts_ns: u64
    pub seq: u64
    pub width: u32
    pub height: u32
    pub format: u32
    pub color: u32
    pub flags: u32
    pub rotation: u32
}

@repr(C) @derive(abi.C, Copy)
pub struct BhDrawItem {
    pub texture: u64
    pub aux_texture: u64
    pub effect: u32
    pub uniform_off: u32
    pub uniform_len: u32
    pub blend: u32
    pub sampler: u32
    pub flags: u32
    pub opacity: f32
    pub reserved: u32
    pub xform: [f32; 6]
    pub uv: [f32; 4]
    pub scissor: [u32; 4]
}

@repr(C) @derive(abi.C, Copy)
pub struct BhTargetPass {
    pub target: u64
    pub pts_ns: u64
    pub first_item: u32
    pub item_count: u32
    pub load: u32
    pub convert: u32
    pub flags: u32
    pub reserved: u32
    pub clear: [f32; 4]
}

@repr(C) @derive(abi.C, Copy)
pub struct BhFramePlanHead {
    pub abi: u32
    pub pass_count: u32
    pub item_count: u32
    pub uniform_bytes: u32
    pub tick_index: u64
    pub deadline_ns: u64
}

@repr(C) @derive(abi.C, Copy)
pub struct BhEvent {
    pub kind: u32
    pub code: u32
    pub subject: u64
    pub a: u64
    pub b: u64
    pub t_ns: u64
}

@repr(C) @derive(abi.C, Copy)
pub struct BhPacket {
    pub encoder: u64
    pub pts_ns: i64
    pub dts_ns: i64
    pub offset: u32
    pub size: u32
    pub flags: u32
    pub track: u32
}

pub fn c_header() -> str {
    abi.c_header("BLOODY_HOST_TYPES_H", [
        abi.C.c_decl(Option<BhTick>.None),
        abi.C.c_decl(Option<BhSourceFrame>.None),
        abi.C.c_decl(Option<BhDrawItem>.None),
        abi.C.c_decl(Option<BhTargetPass>.None),
        abi.C.c_decl(Option<BhFramePlanHead>.None),
        abi.C.c_decl(Option<BhEvent>.None),
        abi.C.c_decl(Option<BhPacket>.None),
    ])
}
```

```blood
namespace bobs.port

@derive(Copy, Eq, Show)
pub struct HostError { pub code: u32 }
@derive(Copy, Eq)
pub struct Fence { pub raw: u64 }
@derive(Copy, Eq)
pub struct ClockId { pub raw: u64 }

pub shareable service Clock {
    fn open(rate: bobs.base.Rational) -> ClockId fails { HostError };
    fn wait(clock: ClockId) -> bobs.hostabi.BhTick;
    fn now_ns() -> u64;
}

pub shareable service Sources {
    fn latch(mut frames: [bobs.hostabi.BhSourceFrame]) -> u64;
}

pub shareable service Gfx {
    fn submit(head: bobs.hostabi.BhFramePlanHead, passes: [bobs.hostabi.BhTargetPass], items: [bobs.hostabi.BhDrawItem], uniforms: [u8]) -> Fence fails { HostError };
}

pub shareable service Events {
    fn poll(mut out: [bobs.hostabi.BhEvent]) -> u64;
}

pub service GfxTape {
    fn submits() -> u64;
    fn items() -> u64;
}

pub layer Gfx.Sim: Gfx, GfxTape {
    let n_submits: Atomic<u64> = Atomic.new(0)
    let n_items: Atomic<u64> = Atomic.new(0)
    fn submit(head: bobs.hostabi.BhFramePlanHead, passes: [bobs.hostabi.BhTargetPass], items: [bobs.hostabi.BhDrawItem], uniforms: [u8]) -> Fence fails { HostError } {
        if head.abi != bobs.hostabi.ABI_VERSION { fail HostError { code: 1 } }
        let n = n_submits.fetch_add(1, .Relaxed)
        let _ = n_items.fetch_add(items.len(), .Relaxed)
        Fence { raw: n + 1 }
    }
    fn submits() -> u64 { n_submits.load(.Relaxed) }
    fn items() -> u64 { n_items.load(.Relaxed) }
}
```

```blood
namespace bobs.host

pub shareable extern service Sys {
    fn abi_version() -> u32 = "bh_abi_version";
    fn now_ns() -> u64 = "bh_now_ns";
    fn clock_open(num: u32, den: u32) -> u64 = "bh_clock_open";
    fn clock_wait(clock: u64, mut out: bobs.hostabi.BhTick) = "bh_clock_wait";
    fn gfx_submit(head: bobs.hostabi.BhFramePlanHead, passes: [bobs.hostabi.BhTargetPass], items: [bobs.hostabi.BhDrawItem], uniforms: [u8]) -> u64 = "bh_gfx_submit";
    fn sources_latch(mut frames: [bobs.hostabi.BhSourceFrame]) -> u64 = "bh_sources_latch";
    fn events_poll(mut out: [bobs.hostabi.BhEvent]) -> u64 = "bh_events_poll";
}

pub layer bobs.port.Gfx.Live: bobs.port.Gfx needs { Sys } {
    fn submit(head: bobs.hostabi.BhFramePlanHead, passes: [bobs.hostabi.BhTargetPass], items: [bobs.hostabi.BhDrawItem], uniforms: [u8]) -> bobs.port.Fence fails { bobs.port.HostError } {
        let raw = Sys.gfx_submit(head, passes, items, uniforms)
        if raw == 0 { fail bobs.port.HostError { code: 3 } }
        bobs.port.Fence { raw }
    }
}

pub bundle Live = { bobs.port.Clock.Live, bobs.port.Gfx.Live, bobs.port.Sources.Live, bobs.port.Events.Live }
```

`Clock.Live`, `Sources.Live` and `Events.Live` have the same shape as `Gfx.Live` and also compiled.

```blood
namespace bobs.engine

@derive(Copy)
pub struct SnapItem {
    pub item: bobs.base.ItemId
    pub source: bobs.base.SourceId
    pub xform: bobs.base.Affine
    pub crop_uv: [f32; 4]
    pub blend: bobs.base.BlendMode
    pub scale: bobs.base.ScaleFilter
    pub opacity: f32
    pub filter_first: u32
    pub filter_count: u32
    pub visible: bool
}

@derive(Copy)
pub struct SnapFilter {
    pub filter: bobs.base.FilterId
    pub effect: u32
    pub uniform_off: u32
    pub uniform_len: u32
    pub aux_texture: u64
}

@derive(Copy)
pub struct SceneRange { pub scene: bobs.base.SceneId, pub first_item: u32, pub item_count: u32 }

@derive(Copy, Eq)
pub enum TransitionKind { Cut, Fade, Swipe, Slide, Stinger, FadeToColor, LumaWipe }

@derive(Copy, Eq)
pub enum Transition {
    Idle { scene: bobs.base.SceneId }
    Running { from: bobs.base.SceneId, to: bobs.base.SceneId, kind: TransitionKind, start_ns: u64, dur_ns: u64 }
}

pub fn Transition.step(t: Transition, now_ns: u64) -> Transition {
    match t {
        .Idle { scene } => Transition.Idle { scene }
        .Running { from, to, kind, start_ns, dur_ns } => if now_ns >= start_ns + dur_ns { Transition.Idle { scene: to } } else { Transition.Running { from, to, kind, start_ns, dur_ns } }
    }
}

pub struct SceneSnapshot {
    pub rev: u64
    pub canvas_w: u32
    pub canvas_h: u32
    pub rate: bobs.base.Rational
    pub program: Transition
    pub preview: Option<bobs.base.SceneId>
    pub scenes: Vec<SceneRange>
    pub items: Vec<SnapItem>
    pub filters: Vec<SnapFilter>
    pub uniforms: Vec<u8>
}

@derive(Copy, Eq)
pub enum OutputState {
    Idle
    Starting { since_ns: u64 }
    Live { since_ns: u64 }
    Reconnecting { attempt: u32, retry_at_ns: u64 }
    Stopping { since_ns: u64 }
    Failed { code: u32 }
}

@derive(Copy, Eq)
pub enum OutputEvent { Start, Connected, Lost { code: u32 }, RetryDue, Stop, Flushed }

@derive(Copy)
pub struct RetryPolicy { pub max_attempts: u32 = 20, pub base_delay_ns: u64 = 2_000_000_000, pub early_retry_after_live_ns: u64 = 30_000_000_000 }

pub fn OutputState.step(s: OutputState, ev: OutputEvent, now_ns: u64, policy: RetryPolicy) -> OutputState {
    match (s, ev) {
        (.Idle, .Start) => OutputState.Starting { since_ns: now_ns }
        (.Failed { .. }, .Start) => OutputState.Starting { since_ns: now_ns }
        (.Starting { .. }, .Connected) => OutputState.Live { since_ns: now_ns }
        (.Reconnecting { .. }, .Connected) => OutputState.Live { since_ns: now_ns }
        (.Starting { .. }, .Lost { code }) => OutputState.Failed { code }
        (.Live { since_ns }, .Lost { .. }) => if now_ns >= since_ns && now_ns - since_ns >= policy.early_retry_after_live_ns { OutputState.Reconnecting { attempt: 0, retry_at_ns: now_ns } } else { OutputState.Reconnecting { attempt: 1, retry_at_ns: now_ns + policy.base_delay_ns } }
        (.Reconnecting { attempt: 0, retry_at_ns }, .Lost { .. }) => {
            let planned_ns = retry_at_ns + policy.base_delay_ns
            OutputState.Reconnecting { attempt: 1, retry_at_ns: if now_ns < planned_ns { planned_ns } else { now_ns + policy.base_delay_ns } }
        }
        (.Reconnecting { attempt: 0, retry_at_ns }, .RetryDue) => if still_connecting && now_ns >= retry_at_ns + policy.base_delay_ns { OutputState.Reconnecting { attempt: 1, retry_at_ns: retry_at_ns + policy.base_delay_ns } } else { s }
        (.Reconnecting { attempt, .. }, .Lost { code }) => if attempt >= policy.max_attempts { OutputState.Failed { code } } else { OutputState.Reconnecting { attempt: attempt + 1, retry_at_ns: now_ns + policy.base_delay_ns } }
        (.Starting { .. }, .Stop) => OutputState.Stopping { since_ns: now_ns }
        (.Live { .. }, .Stop) => OutputState.Stopping { since_ns: now_ns }
        (.Reconnecting { .. }, .Stop) => OutputState.Idle
        (.Stopping { .. }, .Flushed) => OutputState.Idle
        (state, _) => state
    }
}

@derive(Copy, Eq)
pub enum SourceState {
    Closed
    Opening { since_ns: u64 }
    Active { seq: u64, last_pts_ns: u64 }
    Stalled { since_ns: u64 }
    Failed { code: u32, retry_at_ns: u64 }
}

@derive(Copy, Eq)
pub enum WebState {
    Unloaded
    Loading { engine: bobs.base.Engine, since_ns: u64 }
    Ready { engine: bobs.base.Engine }
    Crashed { engine: bobs.base.Engine, restarts: u32, retry_at_ns: u64 }
    Suspended { engine: bobs.base.Engine }
}

pub struct FramePlan {
    pub head: bobs.hostabi.BhFramePlanHead
    pub passes: Vec<bobs.hostabi.BhTargetPass>
    pub items: Vec<bobs.hostabi.BhDrawItem>
    pub uniforms: Vec<u8>
}

pub fn latest_snapshot(fresh: std.sync.Channel<SceneSnapshot>, spare: std.sync.Channel<SceneSnapshot>, move current: SceneSnapshot) -> SceneSnapshot {
    loop (held: SceneSnapshot = move current) {
        match fresh.try_recv() {
            .Ok(next) => {
                let _ = spare.try_send(move held)
                continue(move next)
            }
            .Err(_) => break held
        }
    }
}

pub fn render_tick(snap: SceneSnapshot, mut frames: Vec<bobs.hostabi.BhSourceFrame>, mut plan: FramePlan, tick: bobs.hostabi.BhTick, canvas_target: u64) -> bobs.port.Fence needs { bobs.port.Sources, bobs.port.Gfx } fails { bobs.port.HostError } {
    let n = bobs.port.Sources.latch(mut frames)
    plan.reset(tick, tick.target_ns + snap.rate.frame_ns(1))
    plan_canvas(snap, frames[0..n], canvas_target, mut plan)
    plan.seal()
    bobs.port.Gfx.submit(plan.head, plan.passes, plan.items, plan.uniforms)?
}
```

The probe also compiled `FramePlan.with_capacity`, `reset`, `seal`, `plan_canvas`, `Transition.progress` and the forked `render_loop` in `main`.

**Not compiled (same style, the next types to write):**

```blood
namespace bobs.doc

pub enum SourceKind {
    Display { display: str, cursor: bool }
    Window { window: str, cursor: bool }
    Camera { device: str, w: u32, h: u32, rate: bobs.base.Rational }
    Image { path: str }
    Color { rgba: u32 }
    Text { text: str, font: str, size_pt: f32, rgba: u32 }
    Media { path: str, looping: bool }
    Browser { url: str, w: u32, h: u32, fps: u32, css: str, engine: bobs.base.EngineChoice, stop_when_hidden: bool }
    AudioInput { device: str }
    AudioOutput { device: str }
    AppAudio { app: str }
    Nested { scene: bobs.base.SceneId }
    Group
}

pub enum Cmd {
    AddScene { name: str }
    RemoveScene { scene: bobs.base.SceneId }
    SetProgram { scene: bobs.base.SceneId, kind: u32, dur_ns: u64 }
    SetPreview { scene: Option<bobs.base.SceneId> }
    AddSource { name: str, kind: SourceKind }
    RemoveSource { source: bobs.base.SourceId }
    AddItem { scene: bobs.base.SceneId, source: bobs.base.SourceId }
    SetItemXform { item: bobs.base.ItemId, xform: bobs.base.Affine }
    SetItemVisible { item: bobs.base.ItemId, visible: bool }
    AddFilter { source: bobs.base.SourceId, effect: str }
    SetFilterParam { filter: bobs.base.FilterId, name: str, value: str }
    SetStrip { source: bobs.base.SourceId, gain_db: f32, muted: bool, tracks: u8, sync_ns: i64 }
    SetOutput { output: bobs.base.OutputId, on: bool }
    Undo
    Redo
}

pub struct Rejected { pub why: str }

pub fn Document.apply(mut d: Document, move cmd: Cmd) -> u64 fails { Rejected }
```

Services still to declare in `bobs.port`, each with a Sim layer: `AudioIo`, `Encoders`, `Packets`, `Web`, `Preview`, `Platform`.

## 5. C ABI contract: `host/include/bloody_host.h`

**Rules:**
1. Blood calls the host. The host never calls Blood, so no `allow_callbacks` is needed. Host-to-Blood data moves through polled rings.
2. Every handle is a `uint64_t`. Zero means invalid. A create call that returns 0 sets a per-thread message for `bh_last_error`.
3. A slice is `(pointer, size_t)`. Text is UTF-8 bytes without a terminator. An out-parameter is a pointer to a plain struct.
4. Every struct is generated from the Blood struct of the same name in `bobs.hostabi`. CI fails if the file differs from `bobs.genheader` output.
5. `native/macos` and `native/windows` implement every `bh_*` function. `native/servo_bridge` implements only `bh_web_engine_entry`.

The functions `bh_abi_version`, `bh_now_ns`, `bh_clock_open`, `bh_clock_wait`, `bh_gfx_submit`, `bh_sources_latch` and `bh_events_poll` ran against a stub with these signatures. The rest is design.

```c
#ifndef BLOODY_HOST_H
#define BLOODY_HOST_H
#include <stddef.h>
#include <stdint.h>
#include "bloody_host_types.h"   /* generated: BhTick BhSourceFrame BhDrawItem BhTargetPass BhFramePlanHead BhEvent BhPacket */

#define BH_ABI_VERSION 1u

enum { BH_ROLE_RENDER = 1, BH_ROLE_AUDIO = 2, BH_ROLE_MUX = 3 };
enum { BH_ENGINE_WEBKIT = 1, BH_ENGINE_SERVO = 2, BH_ENGINE_CHROME = 3 };
enum { BH_SRC_DISPLAY = 1, BH_SRC_WINDOW, BH_SRC_APP, BH_SRC_CAMERA, BH_SRC_MEDIA, BH_SRC_IMAGE, BH_SRC_TEXT, BH_SRC_WEB };
enum { BH_TARGET_CANVAS = 1, BH_TARGET_SCRATCH, BH_TARGET_PREVIEW, BH_TARGET_ENCODER, BH_TARGET_VCAM };
enum { BH_CODEC_H264 = 1, BH_CODEC_HEVC, BH_CODEC_AV1, BH_CODEC_AAC, BH_CODEC_OPUS };
enum { BH_BACKEND_AUTO = 0, BH_BACKEND_VIDEOTOOLBOX, BH_BACKEND_NVENC, BH_BACKEND_AMF, BH_BACKEND_QSV, BH_BACKEND_MEDIAFOUNDATION, BH_BACKEND_SOFTWARE };
enum { BH_AUDIO_CAPTURE = 1, BH_AUDIO_LOOPBACK, BH_AUDIO_APP_TAP, BH_AUDIO_RENDER };
enum { BH_SURFACE_IOSURFACE = 1, BH_SURFACE_MACH_PORT, BH_SURFACE_DXGI_NT_HANDLE };
enum { BH_EV_SOURCE_STATE = 1, BH_EV_DEVICE_CHANGE, BH_EV_ENCODER_ERROR, BH_EV_GPU_LOST, BH_EV_WEB_STATE, BH_EV_WEB_AUDIO_PORT, BH_EV_PERMISSION, BH_EV_XRUN };

typedef struct BhInit { uint32_t abi; uint32_t flags; uint64_t ui_host; } BhInit;
typedef struct BhCaps { uint32_t os; uint32_t gfx_api; uint64_t encoders; uint64_t engines; uint64_t features; uint32_t max_texture; uint32_t reserved; } BhCaps;
typedef struct BhRect { int32_t x, y; uint32_t w, h; } BhRect;
typedef struct BhDevice { uint64_t id; uint32_t kind; uint32_t flags; uint32_t w, h; uint8_t name[112]; uint8_t uid[128]; } BhDevice;
typedef struct BhSourceDesc { uint32_t kind; uint32_t flags; uint32_t w, h; uint32_t fps_num, fps_den; uint64_t device; } BhSourceDesc;
typedef struct BhEffectDesc { uint32_t format; uint32_t uniform_bytes; uint32_t textures; uint32_t flags; uint64_t source_hash; } BhEffectDesc;
typedef struct BhImageDesc { uint32_t w, h; uint32_t format; uint32_t flags; } BhImageDesc;
typedef struct BhTargetDesc { uint32_t kind; uint32_t format; uint32_t w, h; uint32_t color; uint32_t flags; uint64_t owner; } BhTargetDesc;
typedef struct BhGfxStats { uint64_t frames, skipped, late; uint64_t gpu_ns_p50, gpu_ns_p99; uint64_t readback_bytes; uint64_t texture_bytes; } BhGfxStats;
typedef struct BhAudioDesc { uint32_t kind; uint32_t rate; uint32_t channels; uint32_t quantum; uint64_t app; } BhAudioDesc;
typedef struct BhAudioStamp { uint64_t pts_ns; uint64_t frames_total; uint32_t rate; uint32_t dropped; } BhAudioStamp;
typedef struct BhVideoEncDesc { uint32_t codec; uint32_t backend; uint32_t w, h; uint32_t fps_num, fps_den; uint32_t bitrate_kbps, max_kbps; uint32_t keyint_frames; uint32_t bframes; uint32_t rate_control; uint32_t profile; uint32_t format; uint32_t color; uint32_t flags; uint32_t queue; } BhVideoEncDesc;
typedef struct BhAudioEncDesc { uint32_t codec; uint32_t rate; uint32_t channels; uint32_t bitrate_kbps; uint32_t track; uint32_t queue; } BhAudioEncDesc;
typedef struct BhWebDesc { uint32_t engine; uint32_t w, h; uint32_t fps; uint32_t flags; uint32_t reserved; } BhWebDesc;
typedef struct BhInput { uint32_t kind; uint32_t mods; float x, y; float dx, dy; uint32_t key; uint32_t text_utf32; } BhInput;
typedef struct BhSurface { uint32_t kind; uint32_t format; uint64_t handle; uint32_t w, h; uint32_t flags; uint32_t reserved; } BhSurface;

/* runtime: any thread unless noted */
uint32_t bh_abi_version(void);
uint32_t bh_init(const BhInit *init);                          /* main thread */
void     bh_shutdown(void);                                    /* main thread */
uint64_t bh_now_ns(void);
uint32_t bh_caps(BhCaps *out);
uint64_t bh_last_error(uint8_t *msg, size_t cap);              /* calling thread; returns length */
uint32_t bh_thread_promote(uint32_t role);                     /* the thread promotes itself */
uint64_t bh_events_poll(BhEvent *out, size_t cap);             /* one reader: T0 */
uint64_t bh_enum(uint32_t kind, BhDevice *out, size_t cap);    /* returns the total count */
uint32_t bh_permission(uint32_t kind, uint32_t request);

/* clock: T1 */
uint64_t bh_clock_open(uint32_t num, uint32_t den);
void     bh_clock_wait(uint64_t clock, BhTick *out);
uint32_t bh_clock_follow(uint64_t clock, uint64_t source, int64_t guard_ns);   /* source 0 = free run */
uint32_t bh_clock_demand(uint64_t clock, uint32_t consumers);                   /* 0 parks the clock */
void     bh_clock_close(uint64_t clock);

/* video sources: open/close on T0, latch on T1 */
uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len);
uint32_t bh_source_update(uint64_t source, const uint8_t *config, size_t config_len);
uint32_t bh_source_active(uint64_t source, uint32_t active);
uint32_t bh_source_starting(uint64_t source);
void     bh_source_close(uint64_t source);
uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap);  /* a texture stays valid until the next latch */

/* graphics: create on T0 or T1, submit on T1 */
uint64_t bh_gfx_effect(const BhEffectDesc *desc, const uint8_t *code, size_t code_len);
uint64_t bh_gfx_image(const BhImageDesc *desc, const uint8_t *pixels, size_t len);
uint64_t bh_gfx_target(const BhTargetDesc *desc);
void     bh_gfx_release(uint64_t object);
uint64_t bh_gfx_submit(const BhFramePlanHead *head, const BhTargetPass *passes, size_t n_passes, const BhDrawItem *items, size_t n_items, const uint8_t *uniforms, size_t n_uniforms);
uint32_t bh_gfx_stats(BhGfxStats *out);
uint64_t bh_gfx_lost_frames(void);

/* preview underlay: T0 */
uint64_t bh_preview_open(uint64_t ui_host, const BhRect *rect_px);              /* returns a target */
uint32_t bh_preview_place(uint64_t preview, const BhRect *rect_px, uint32_t visible);
void     bh_preview_close(uint64_t preview);

/* audio: open/close on T0, read/write/wait on T2 */
uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len);
uint64_t bh_audio_read(uint64_t port, float *pcm, size_t cap_samples, BhAudioStamp *stamp);
uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns);
uint32_t bh_audio_wait(uint64_t deadline_ns);
void     bh_audio_close(uint64_t port);
uint64_t bh_fxplug_open(uint32_t format, const uint8_t *path, size_t path_len, uint32_t rate, uint32_t channels);
uint32_t bh_fxplug_process(uint64_t plug, float *pcm, size_t frames);
uint64_t bh_fxplug_state(uint64_t plug, uint8_t *out, size_t cap);
uint32_t bh_fxplug_restore(uint64_t plug, const uint8_t *state, size_t len);
void     bh_fxplug_close(uint64_t plug);

/* encoders: open/close on T0, push on T2, read on T3 */
uint64_t bh_venc_open(const BhVideoEncDesc *desc);
uint64_t bh_venc_target(uint64_t encoder);                     /* use with BH PASS_ENCODE */
uint32_t bh_venc_control(uint64_t encoder, uint32_t op, uint64_t value);
uint64_t bh_aenc_open(const BhAudioEncDesc *desc);
uint32_t bh_aenc_push(uint64_t encoder, const float *pcm, size_t samples, uint64_t pts_ns);
void     bh_enc_close(uint64_t encoder);
uint64_t bh_packets_read(uint32_t queue, BhPacket *heads, size_t cap_heads, uint8_t *bytes, size_t cap_bytes);
uint32_t bh_packets_wait(uint32_t queue, uint64_t deadline_ns);

/* browser sources: T0 */
uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len);
uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len);   /* returns a source */
uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len);
uint32_t bh_web_input(uint64_t source, const BhInput *event);

/* virtual camera: T0 */
uint64_t bh_vcam_open(const BhTargetDesc *desc);               /* returns a target */
void     bh_vcam_close(uint64_t vcam);

/* web engine plug-in ABI: implemented by web_wk.m, web_webview2.c, servo_bridge, the Chrome helper */
typedef struct BhWebHost {
    uint32_t abi; uint32_t reserved; void *ctx;
    void     (*frame)(void *ctx, uint64_t view, const BhSurface *surface, uint64_t pts_ns);
    void     (*audio)(void *ctx, uint64_t view, const float *pcm, size_t frames, uint32_t channels, uint32_t rate, uint64_t pts_ns);
    void     (*event)(void *ctx, uint64_t view, uint32_t kind, uint32_t code, const uint8_t *text, size_t len);
    uint64_t (*now_ns)(void);
} BhWebHost;

typedef struct BhWebEngine {
    uint32_t abi; uint32_t engine;
    uint64_t (*open)(const BhWebDesc *desc, const uint8_t *url, size_t url_len);
    uint32_t (*command)(uint64_t view, uint32_t op, const uint8_t *arg, size_t len);
    uint32_t (*input)(uint64_t view, const BhInput *event);
    uint32_t (*tick)(uint64_t view, uint64_t target_ns);        /* host-driven refresh */
    void     (*close)(uint64_t view);
    void     (*shutdown)(void);
} BhWebEngine;

uint32_t bh_web_engine_entry(const BhWebHost *host, BhWebEngine *out);
#endif
```

**Web engines and frame transport:**
- A web engine gives frames as a `BhSurface` (IOSurface id, Mach port or DXGI NT handle). The same contract works in-process and across processes.
- The host puts the surface into the source mailbox, so the compositor sees a browser source as a normal `BhSourceFrame`.

**Engine fallback (`EngineChoice.resolve`):**
- `Chrome` on Windows uses WebView2 with a CompositionController, captured by WGC.
- `Chrome` on macOS uses the helper in `native/web_helper` (installed Chrome, or a CEF pack downloaded on demand).

## 6. Roadmap

Each gate is a number that `tools/gate` prints as JSON and compares with `perf/budgets.toml`. A phase is done only when its live check passes on real hardware. Budgets relative to OBS use the Phase 0 baseline. The absolute numbers below are targets; nothing is measured yet.

| Phase | Slice | Live check | Gates (fail = phase not done) |
|---|---|---|---|
| **0 Foundation** | Workspace, generated header, Metal executor, ScreenCaptureKit display source, preview underlay, PLL clock, Lxxvii window. Windows: build in CI, window, child swapchain, WGC source. Spikes for G1–G5. OBS 33 baseline on a fixed scene. | Run 60 s with one 1080p60 display source in the preview on each OS. | `readback_bytes` = 0. Submit interval p99 within 1.0 ms of 16.667 ms over 3600 frames. Warm tick allocations = 0. UI thread wakeups = 0 per second with a static UI and a live preview. RSS ≤ 60 MB. Binary ≤ 5 MB. Idle CPU ≤ 1 % of one core. Snapshot link p99 ≤ 50 µs, or switch to the host triple buffer. Each of G1–G5 has a recorded yes or no. |
| **1 Record** | Scenes, items, transforms. Display, window, camera, image, colour, text sources. Microphone and desktop audio. One mix track. VideoToolbox and one Windows hardware encoder. AAC. MP4 and MKV. Scene collection save and load. | Record 10 minutes of 1080p60 with a flash-and-beep test source. | 0 dropped or repeated frames in the file. A/V offset ≤ 20 ms. Capture-to-encode p50 ≤ one frame + 4 ms. CPU ≤ 50 % of the OBS baseline. RSS ≤ 25 % of the OBS baseline. |
| **2 Browser and stream** | WKWebView engine, WebView2 engine, Servo bridge, `engine` parameter, watchdog. RTMP and enhanced RTMP with reconnect. NVENC, AMF, QSV. Core filters and LUTs. Transitions. | Stream 1 hour to a local ingest with 3 forced network drops. Kill a browser worker during the stream. Run a suite of 20 real overlay pages. | Reconnect after each drop. Drift ≤ 40 ms. After the kill the source returns in ≤ 3 s and submit p99 stays ≤ 1 ms. Suite: Chrome engine 20/20, WebKit ≥ 19/20, Servo measured and reported. macOS bundle ≤ 15 MB. Windows base ≤ 15 MB, Servo pack size reported. |
| **3 Audio and studio** | 6 tracks, monitoring, audio filters, VST3 and AU, sync offset. Studio Mode, multiview, projectors. Replay Buffer. Global hotkeys. Profiles. | 1 hour session with 12 strips and 4 filters each. Save a 60 s replay. | Mix quantum p99 ≤ 1 ms. 0 xruns. 0 allocations. Monitor latency ≤ 20 ms. Replay save ≤ 1 s. Replay memory within 10 % of bitrate × duration. |
| **4 Outputs and control** | SRT, WHIP, multitrack video. Virtual Camera. obs-websocket v5. Lua. OBS scene-collection import. | Send one request script to OBS 33 and to Bloody-OBS. Open the virtual camera in another app. Run SRT for 1 hour at 2 % packet loss. | Equal response shapes for ≥ 95 % of requests, the rest listed. Virtual camera at 1080p30. SRT holds with 0 fatal errors. |
| **5 Parity and hardening** | C plugin ABI. Remaining sources and filters. User WGSL shaders. HDR and P010. AV1. Windows game capture. Installer. | 24 h soak. Walk every row of `docs/feature-map.md`. | Every parity row has a passing live check. RSS growth ≤ 2 % in 24 h. 0 dropped frames caused by the app. Final footprint table against OBS. |

## Decisions for the owner

1. **Plugin compatibility.** (A, recommended) Our own C ABI with no libobs binary compatibility: libobs plugins link Qt and libobs internals. (B) A libobs shim later.
2. **Windows graphics API.** (A, recommended) Direct3D 11 first, because every capture and encoder API there is D3D11-native. (B) Direct3D 12 from the start.
3. **Software encoders and FFmpeg.** (A, recommended) An optional download pack (x264, SVT-AV1, FFmpeg demux), so the base stays small. (B) Bundle x264.
4. **`pkg/ui` gaps on Windows (R2).** (A, recommended) Child-HWND underlay without a fork, plus an upstream request for an HWND accessor and a shared-texture bind. (B) Fork `pkg/ui` through a `.Git` dependency.
5. The three decisions in `open-decisions.md` stay open: the MVP list, the Phase 0 go-ahead, and the Chrome fallback on macOS. Blood 0.0.22 is already installed.

## Risks

- Blood is pre-alpha and its Windows support is experimental. Pin `toolchain: "0.0.22"` and commit `package.lock`.
- G2 (off-screen WKWebView at 60 fps) has three candidate routes: `CARenderer`, ScreenCaptureKit on a helper window, or a helper process. None is tested.
- All WKWebViews in one process may share one WebKit GPU process (guess). Then one process tap carries the mixed audio of all browser sources. Per-source workers avoid this.
- Servo's compatibility with real stream widgets is unknown. The Phase 2 suite measures it.