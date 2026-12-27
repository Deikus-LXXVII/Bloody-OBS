# Bloody-OBS

A lightweight, native streaming and recording studio written in Blood (`v0.0.22`) for macOS (Apple Silicon) and Windows 11 (x64), targeting full OBS Studio feature parity with minimal CPU, GPU, memory, and disk overhead.

## Highlights

- **Zero-copy GPU pipeline:** Metal + VideoToolbox on macOS and Direct3D 11 + Media Foundation / NVENC on Windows with `0 B` CPU pixel readback on hardware encode and preview paths.
- **Native capture and audio:** ScreenCaptureKit, AVFoundation, CoreAudio (macOS); Windows Graphics Capture (WGC), WASAPI capture/loopback, Media Foundation, and DirectShow Virtual Camera (Windows).
- **Non-Chrome default browser sources:** Uses system `WKWebView` on macOS and `Servo` (`servo_bridge`) or system `WebView2` on Windows, with a per-source engine selector (`Auto`, `WebKit`, `Servo`, `Chrome`).
- **OBS compatibility:** Imports OBS Studio scene collections and profiles, speaks the `obs-websocket` v5 protocol (`crates/ctl`, `crates/net`), supports RTMP/RTMPS, SRT, RIST, HLS, MKV, Hybrid MP4, FLV, Replay Buffer, 12 GPU video filters, 10 audio filters, Lua and Python scripting, Studio Mode, and English/Russian UI.
- **Built-in over-the-air updates:** Checks GitHub Releases over HTTPS with strict host and repository path scoping, streams downloads with SHA-256 verification before handoff, blocks installation while streaming, recording, replay buffer, virtual camera, or remuxing are active, and hands off cleanly to the Windows NSIS installer or macOS atomic `.app` swapper.

## Architecture

Core logic lives in pure Blood crates (`caps: []`, zero FFI):

- `crates/base`, `crates/hostabi`, `crates/doc`, `crates/fx`, `crates/compose`, `crates/mix`, `crates/mux`, `crates/ctl`, `crates/port`
- Runtime and protocol crates: `crates/engine`, `crates/net`, `crates/script`, `crates/pyhost`, `crates/studio`, `crates/shell`
- Native platform shims behind a generated C ABI (`host/include/bloody_host_types.h`): `host/native/macos/` (Objective-C / Metal / VideoToolbox / ScreenCaptureKit / CoreAudio / WebKit), `host/native/windows/` (C / D3D11 / WGC / Media Foundation / WASAPI / WebView2), `host/native/servo_bridge/` (Rust), `host/native/chrome_bridge/` (Rust), and `plugins/vcam_dshow/` (Windows DirectShow Virtual Camera DLL).

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/OBS-PARITY-MATRIX.md](docs/OBS-PARITY-MATRIX.md) for module boundaries and parity details.

## Building from Source

Requires the [Blood `v0.0.22`](https://github.com/anomalyco/blood) toolchain and Clang/LLVM.

### macOS (Apple Silicon)

```bash
export PATH="$HOME/.blood/bin:$PATH"
blood check
blood test
bash packaging/macos/make_app_bundle.sh dist/macos
```

This builds `dist/macos/Bloody-OBS.app` (ad-hoc signed), `Bloody-OBS-<version>-macos-arm64.zip`, and its `.sha256` checksum file.

### Windows 11 (x64)

```powershell
$env:BLOOD_CC = "C:\Program Files\LLVM\bin\clang.exe"
blood.exe check
blood.exe test
blood.exe build --opt s --lto full bobs.app.main -o dist\bloody-obs.exe
powershell -ExecutionPolicy Bypass -File plugins\vcam_dshow\build_win.ps1 -OutDir dist
powershell -ExecutionPolicy Bypass -File packaging\windows\make_bundle.ps1 -OutDir dist\stage -AppExe dist\bloody-obs.exe -Plugins @( "dist\bloody_vcam_dshow.dll" )
```

To build the NSIS x64 installer (`Bloody-OBS-Setup-<version>-x64.exe` + `.sha256`), run `packaging/windows/make_installer.ps1` on Windows or `packaging/windows/make_installer.sh` on macOS/Linux with NSIS 3 (`makensis`).

## Updates and Signatures

Official builds are distributed via GitHub Releases as unsigned Windows installers and ad-hoc-signed macOS `.app` archives paired with `.sha256` checksums. Configure automatic update checks and automatic installation in `Settings -> General -> Updates`, or trigger a manual check from `Help -> Check for Updates`.

## License

Bloody-OBS is licensed under the GNU General Public License v2.0 or later (`GPL-2.0-or-later`), matching OBS Studio. See [COPYING](COPYING) for the full license text.
