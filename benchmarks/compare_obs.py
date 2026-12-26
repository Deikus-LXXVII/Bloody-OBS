#!/usr/bin/env python3
import argparse
import array
import ctypes
import json
import os
import platform
import plistlib
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BUDGETS_PATH = REPO_ROOT / "perf" / "budgets.toml"
BYTES_PER_MB = 1_000_000
GATE_TIMEOUT_S = 120
LONG_JITTER_TIMEOUT_S = 240
RECORD_CHECK_FRAMES = 120
RECORD_CHECK_TIMEOUT_S = 120
AUDIO_RATE_HZ = 48_000
ONSET_LEVEL = 0.01
SILENT_START_LEVEL = 0.05
IDLE_SETTLE_S = 6.0
WINDOW_TIMEOUT_S = 60.0
WINDOW_MIN_SIDE = 200.0
TERMINATE_TIMEOUT_S = 15
WEBSOCKET_PROBE_TIMEOUT_S = 2.0
RUSAGE_INFO_V4 = 4
RUSAGE_V4_COUNTERS = (
    "user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size", "resident_size", "phys_footprint",
    "proc_start_abstime", "proc_exit_abstime", "child_user_time", "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups",
    "child_pageins", "child_elapsed_abstime", "diskio_bytesread", "diskio_byteswritten", "cpu_time_qos_default", "cpu_time_qos_maintenance",
    "cpu_time_qos_background", "cpu_time_qos_utility", "cpu_time_qos_legacy", "cpu_time_qos_user_initiated", "cpu_time_qos_user_interactive",
    "billed_system_time", "serviced_system_time", "logical_writes", "lifetime_max_phys_footprint", "instructions", "cycles",
    "billed_energy", "serviced_energy", "interval_max_phys_footprint", "runnable_time",
)
MAC_OBS_BINARY = Path("Contents") / "MacOS" / "OBS"
OBS_CONFIG_PARTS = ("Library", "Application Support", "obs-studio")
OBS_ARGUMENTS = ("--multi", "--disable-updater", "--disable-missing-files-check")
SCOPED_PHASES = ("phase0", "phase1", "phase2")
OBS_COMPONENTS = ("cef", "ffmpeg_x264", "qt", "other", "total")
OBS_LABELS = {"cef": "CEF (browser)", "ffmpeg_x264": "FFmpeg + x264", "qt": "Qt", "other": "Other", "total": "Total"}
FFMPEG_PREFIXES = ("libav", "libsw", "libx264", "libpostproc", "avcodec", "avdevice", "avfilter", "avformat", "avutil", "swresample", "swscale", "postproc", "x264")
QT_PLUGIN_DIRS = ("platforms", "styles", "imageformats", "iconengines")
WINDOWS_CEF_NAMES = ("libcef", "chrome_elf", "icudtl", "snapshot_blob", "v8_context_snapshot", "obs-browser", "libegl", "libglesv2", "vk_swiftshader", "vulkan-1")

GATE_BUDGETS = {
    "readback_bytes_max": (("host_readback_bytes",), 1.0, "live GPU submit of canvas frames on the host; no encoder or preview pass"),
    "submit_interval_p99_jitter_ms_max": (("host_clock_jitter_p99_ns",), 1e-6, "host clock over {ticks} ticks with a live GPU canvas submit on each tick"),
    "warm_tick_heap_allocs_max": (("warm_render_tick_allocs",), 1.0, "render tick over Gfx.Sim"),
    "snapshot_link_p99_us_max": (("snapshot_link_p99_ns", "snapshot_link_mt_p99_ns", "snapshot_link_mt_publish_p99_ns"), 1e-3, "worst of one-thread round trip, contended receive and contended publish"),
    "audio_quantum_p99_ms_max": (("audio_quantum_p99_ns",), 1e-6, "6 strips, 4 filters each, 6 tracks"),
    "audio_heap_allocs_max": (("audio_quantum_allocs",), 1.0, "1000 warm quanta"),
    "audio_xruns_max": (("audio_underruns",), 1.0, "jitter buffer underruns, no audio device"),
}

NOT_MEASURED_REASONS = {
    "rss_mb_max": "not measured",
    "static_ui_wakeups_per_sec_max": "pass --app-bin and --app-idle-seconds (macOS only)",
    "idle_cpu_pct_one_core_max": "pass --app-bin and --app-idle-seconds",
    "dropped_frames_max": "needs the 10 minute recording check",
    "av_offset_ms_max": "pass --app-bin and --record-check",
    "capture_to_encode_p50_ms_max": "not measured by this script",
    "cpu_ratio_vs_obs_max": "needs a recording comparison; --compare-obs measures idle only",
    "rss_ratio_vs_obs_max": "needs a recording comparison; --compare-obs measures idle only",
    "browser_restart_recovery_s_max": "not measured by this script",
    "macos_bundle_mb_max": "no app bundle yet",
    "windows_base_mb_max": "no Windows package yet",
    "browser_handoff_p99_ms_max": "not measured by this script",
}

IDLE_ROWS = (
    ("Resident size (MB)", "resident_bytes", 1 / BYTES_PER_MB),
    ("phys_footprint (MB)", "footprint_bytes", 1 / BYTES_PER_MB),
    ("Idle CPU (% of one core)", "cpu_pct_one_core", 1.0),
    ("Wakeups per second", "wakeups_per_sec", 1.0),
    ("Instructions per second", "instructions_per_sec", 1.0),
    ("Cycles per second", "cycles_per_sec", 1.0),
    ("Launch to first window (ms, warm cache)", "launch_to_window_ms", 1.0),
    ("Processes", "processes", 1.0),
)


def walk_files(root):
    for directory, _, names in os.walk(root, followlinks=False):
        for name in names:
            path = Path(directory) / name
            if not path.is_symlink() and path.is_file():
                yield path


def classify_macos(parts):
    if any(part.startswith(("Chromium Embedded Framework", "OBS Helper", "obs-browser")) for part in parts):
        return "cef"
    if parts[-1].startswith(FFMPEG_PREFIXES):
        return "ffmpeg_x264"
    if any(part.startswith("Qt") and part.endswith(".framework") for part in parts):
        return "qt"
    if "PlugIns" in parts and any(part in QT_PLUGIN_DIRS for part in parts):
        return "qt"
    return "other"


def classify_windows(parts):
    lowered = [part.lower() for part in parts]
    name = lowered[-1]
    in_plugin_binaries = "obs-plugins" in lowered
    if name.startswith(WINDOWS_CEF_NAMES) or (in_plugin_binaries and name.endswith(".pak")):
        return "cef"
    if name.endswith(".dll") and name.startswith(FFMPEG_PREFIXES):
        return "ffmpeg_x264"
    if name.startswith(("qt6", "qt5")) or any(part in QT_PLUGIN_DIRS for part in lowered[:-1]):
        return "qt"
    return "other"


def obs_candidates():
    if sys.platform == "darwin":
        return [Path("/Applications/OBS.app"), Path.home() / "Applications" / "OBS.app"], classify_macos
    if os.name == "nt":
        program_files = Path(os.environ.get("ProgramFiles", r"C:\Program Files"))
        return [program_files / "obs-studio"], classify_windows
    return [], classify_macos


def measure_obs():
    candidates, classify = obs_candidates()
    root = next((candidate for candidate in candidates if candidate.is_dir()), None)
    if root is None:
        return {"installed": False}
    sizes = dict.fromkeys(OBS_COMPONENTS, 0)
    for path in walk_files(root):
        size = path.stat().st_size
        sizes[classify(path.relative_to(root).parts)] += size
        sizes["total"] += size
    return {"installed": True, "path": str(root), "bytes": sizes}


def windows_peak_working_set(process):
    import ctypes
    from ctypes import wintypes

    class ProcessMemoryCounters(ctypes.Structure):
        _fields_ = [("cb", wintypes.DWORD), ("PageFaultCount", wintypes.DWORD)] + [
            (name, ctypes.c_size_t)
            for name in (
                "PeakWorkingSetSize",
                "WorkingSetSize",
                "QuotaPeakPagedPoolUsage",
                "QuotaPagedPoolUsage",
                "QuotaPeakNonPagedPoolUsage",
                "QuotaNonPagedPoolUsage",
                "PagefileUsage",
                "PeakPagefileUsage",
            )
        ]

    counters = ProcessMemoryCounters()
    counters.cb = ctypes.sizeof(counters)
    query = ctypes.windll.kernel32.K32GetProcessMemoryInfo
    query.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD]
    if not query(int(process._handle), ctypes.byref(counters), counters.cb):
        raise ctypes.WinError()
    return counters.PeakWorkingSetSize


def wait_with_peak_rss(process):
    if os.name == "nt":
        process.wait()
        return process.returncode, windows_peak_working_set(process)
    _, status, usage = os.wait4(process.pid, 0)
    process.returncode = os.waitstatus_to_exitcode(status)
    bytes_per_unit = 1 if platform.system() == "Darwin" else 1024
    return process.returncode, usage.ru_maxrss * bytes_per_unit


def run_gate_once(gate_bin, long_jitter):
    command = [str(gate_bin)] + (["--long-jitter"] if long_jitter else [])
    with tempfile.TemporaryFile() as captured:
        started = time.perf_counter()
        process = subprocess.Popen(command, cwd=REPO_ROOT, stdout=captured)
        watchdog = threading.Timer(LONG_JITTER_TIMEOUT_S if long_jitter else GATE_TIMEOUT_S, process.kill)
        watchdog.start()
        try:
            exit_code, peak_rss = wait_with_peak_rss(process)
        finally:
            watchdog.cancel()
        wall_ms = (time.perf_counter() - started) * 1000.0
        captured.seek(0)
        text = captured.read().decode("utf-8", errors="replace")
    try:
        report = json.loads(text)
    except json.JSONDecodeError:
        report = {"error": f"gate printed invalid JSON: {text[:200]!r}", "all_gates_passed": False}
    return {"exit_code": exit_code, "wall_ms": wall_ms, "peak_rss_bytes": peak_rss, "report": report}


def summarize(values):
    return {"median": statistics.median(values), "min": min(values), "max": max(values)}


def summarize_metrics(runs):
    collected = {}
    for run in runs:
        for name, value in run["report"].items():
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                collected.setdefault(name, []).append(value)
    return {name: summarize(values) for name, values in collected.items()}


def judge(limit, values, expected_count):
    if len(values) != expected_count:
        return {"status": "fail", "limit": limit, "reason": "a run did not report this value"}
    return {"status": "pass" if max(values) <= limit else "fail", "limit": limit, **summarize(values)}


def worst_gate_values(runs, metrics, scale):
    return [max(run["report"][metric] for metric in metrics) * scale for run in runs if all(metric in run["report"] for metric in metrics)]


def directory_bytes(path):
    if path.is_file():
        return path.stat().st_size
    return sum(item.stat().st_size for item in walk_files(path))


def summarize_idle_runs(samples):
    errors = [sample["error"] for sample in samples if "error" in sample]
    valid = [sample for sample in samples if "error" not in sample]
    keys = ("launch_to_window_ms", "seconds", "processes", "resident_bytes", "footprint_bytes", "cpu_pct_one_core", "wakeups_per_sec", "instructions_per_sec", "cycles_per_sec")
    result = {"runs": len(samples), "samples": samples}
    version = next((sample["version"] for sample in samples if "version" in sample), None)
    if version is not None:
        result["version"] = version
    if errors:
        result["error"] = "; ".join(errors)
        result["errors"] = errors
        return result
    summary = {}
    for key in keys:
        values = [sample[key] for sample in valid if sample.get(key) is not None]
        if values:
            summary[key] = summarize(values)
            result[key] = summary[key]["median"]
        else:
            result[key] = None
    result["summary"] = summary
    return result


def measure_app_idle(app_bin, seconds, ws_port=None):
    owner_state = Path.home() / ".bloody-obs"
    stamps = file_stamps(owner_state)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        home = Path(folder)
        environment = {
            **os.environ,
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "USERPROFILE": str(home),
            "LOCALAPPDATA": str(home),
            "APPDATA": str(home),
        }
        ws_arguments = [] if ws_port is None else ["--ws-port", str(ws_port)]
        result = measure_idle([str(app_bin), *ws_arguments], seconds, environment, ws_port)
    if file_stamps(owner_state) != stamps:
        result["error"] = "the owner's Bloody-OBS state folder changed during the run"
    return result


def free_local_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def measure_ws_idle_series(app_bin, seconds, count):
    return summarize_idle_runs([measure_app_idle(app_bin, seconds, free_local_port()) for _ in range(count)])


def measure_idle_series(app_bin, obs, seconds, count, compare_obs):
    app_samples = []
    obs_samples = []
    for index in range(count):
        if compare_obs and index % 2 == 1:
            obs_samples.append(measure_obs_idle(obs, seconds))
            app_samples.append(measure_app_idle(app_bin, seconds))
        else:
            app_samples.append(measure_app_idle(app_bin, seconds))
            if compare_obs:
                obs_samples.append(measure_obs_idle(obs, seconds))
    app_idle = summarize_idle_runs(app_samples)
    obs_idle = summarize_idle_runs(obs_samples) if compare_obs else None
    return app_idle, obs_idle


def app_measurements(app_idle, record, app_bundle_bytes=None, windows_bundle_bytes=None):
    measured = {}
    if app_idle is not None:
        idle_runs = int(app_idle.get("runs", 1))
        if "error" in app_idle:
            for key in ("rss_mb_max", "idle_cpu_pct_one_core_max", "static_ui_wakeups_per_sec_max"):
                measured[key] = ([], idle_runs, f"app idle run failed: {app_idle['error']}")
        else:
            samples = app_idle.get("samples", [app_idle])
            seconds = app_idle["seconds"]
            mem_key = "footprint_bytes" if sys.platform == "darwin" else "resident_bytes"
            mem_label = "phys_footprint" if sys.platform == "darwin" else "WorkingSetSize"
            mem_values = [sample[mem_key] / BYTES_PER_MB for sample in samples]
            cpu_values = [sample["cpu_pct_one_core"] for sample in samples]
            measured["rss_mb_max"] = (mem_values, idle_runs, f"bloody-obs idle window {mem_label} ({idle_runs} runs); resident median {app_idle['resident_bytes'] / BYTES_PER_MB:.1f} MB")
            measured["idle_cpu_pct_one_core_max"] = (cpu_values, idle_runs, f"bloody-obs idle window over {seconds:.0f} s ({idle_runs} runs)")
            wakeup_values = [sample["wakeups_per_sec"] for sample in samples if sample.get("wakeups_per_sec") is not None]
            if wakeup_values:
                measured["static_ui_wakeups_per_sec_max"] = (wakeup_values, idle_runs, f"process-wide pkg idle plus interrupt wakeups over {seconds:.0f} s ({idle_runs} runs); includes the render clock, so an upper bound for the UI thread")
    if record is not None:
        if record["status"] == "not_measured":
            measured["av_offset_ms_max"] = (None, 1, record["reason"])
        else:
            values = [abs(record["av_offset_ms"])] if record["status"] == "measured" else []
            measured["av_offset_ms_max"] = (values, 1, record["basis"])
            report = record.get("report")
            if isinstance(report, dict) and "frames" in report and "video_packets" in report:
                dropped = max(0, int(report["frames"]) - int(report["video_packets"]))
                measured["dropped_frames_max"] = ([float(dropped)], 1, f"--record-test frames={report['frames']} video_packets={report['video_packets']}")
    if app_bundle_bytes is not None:
        measured["macos_bundle_mb_max"] = ([app_bundle_bytes / BYTES_PER_MB], 1, "measured Bloody-OBS.app directory size on disk")
    if windows_bundle_bytes is not None:
        measured["windows_base_mb_max"] = ([windows_bundle_bytes / BYTES_PER_MB], 1, "measured Windows portable bundle size on disk")
    return measured


def evaluate_budgets(budgets, runs, gate_bytes, app_bytes=None, measured=None, ticks=60):
    measured = measured or {}
    if app_bytes is None:
        binary_bytes, binary_basis = gate_bytes, "proxy: gate binary; pass --app-bin to measure the app"
    else:
        binary_bytes, binary_basis = app_bytes, "bloody-obs app binary"
    proxies = {
        "rss_mb_max": ([run["peak_rss_bytes"] / BYTES_PER_MB for run in runs], "proxy: gate runner process, not the app"),
        "binary_mb_max": ([binary_bytes / BYTES_PER_MB] * len(runs), binary_basis),
    }
    rows = []
    for phase, entries in budgets.items():
        for key, limit in entries.items():
            if key in GATE_BUDGETS:
                metrics, scale, basis = GATE_BUDGETS[key]
                row = {**judge(limit, worst_gate_values(runs, metrics, scale), len(runs)), "basis": basis.format(ticks=ticks)}
            elif key in measured:
                values, expected_count, basis = measured[key]
                row = {**judge(limit, values, expected_count), "basis": basis} if values is not None else {"status": "not_measured", "limit": limit, "basis": basis}
            elif key in proxies:
                values, basis = proxies[key]
                row = {**judge(limit, values, len(runs)), "basis": basis}
            elif phase in SCOPED_PHASES:
                row = {"status": "not_measured", "limit": limit, "basis": NOT_MEASURED_REASONS.get(key, "no measurement defined")}
            else:
                continue
            rows.append({"phase": phase, "budget": key, **row})
    return rows


def decode_mono(ffmpeg, path):
    command = [ffmpeg, "-v", "error", "-xerror", "-i", str(path), "-map", "0:a:0", "-f", "f32le", "-ac", "1", "-ar", str(AUDIO_RATE_HZ), "-"]
    samples = array.array("f")
    samples.frombytes(subprocess.run(command, check=True, capture_output=True, timeout=RECORD_CHECK_TIMEOUT_S).stdout)
    return samples


def probe_streams(ffprobe, path):
    command = [ffprobe, "-v", "error", "-show_entries", "stream=codec_type,start_time,duration", "-of", "json", str(path)]
    output = subprocess.run(command, check=True, capture_output=True, timeout=RECORD_CHECK_TIMEOUT_S).stdout
    return {stream["codec_type"]: stream for stream in json.loads(output)["streams"]}


def av_timing(ffmpeg, ffprobe, path):
    streams = probe_streams(ffprobe, path)
    subprocess.run([ffmpeg, "-v", "error", "-xerror", "-i", str(path), "-f", "null", "-"], check=True, capture_output=True, timeout=RECORD_CHECK_TIMEOUT_S)
    samples = decode_mono(ffmpeg, path)
    onset = next((index for index, value in enumerate(samples) if abs(value) > ONSET_LEVEL), None)
    if onset is None:
        raise ValueError("the decoded audio is silent")
    video_start = float(streams["video"]["start_time"])
    audio_start = float(streams["audio"]["start_time"])
    video_end = video_start + float(streams["video"]["duration"])
    audio_end = audio_start + len(samples) / AUDIO_RATE_HZ
    return {
        "av_offset_ms": (audio_start + onset / AUDIO_RATE_HZ - video_start) * 1000.0,
        "starts_from_silence": abs(samples[0]) < SILENT_START_LEVEL,
        "audio_tail_ms": (audio_end - video_end) * 1000.0,
    }


def measure_record(app_bin, av_limit_ms, frames=RECORD_CHECK_FRAMES):
    ffmpeg, ffprobe = shutil.which("ffmpeg"), shutil.which("ffprobe")
    if ffmpeg is None or ffprobe is None:
        return {"status": "not_measured", "reason": "ffmpeg and ffprobe are not on PATH"}
    timeout_s = max(RECORD_CHECK_TIMEOUT_S, int(frames / 30) + 120)
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "record-check.mp4"
        try:
            command = [str(app_bin), "--record-test", str(path), "--frames", str(frames)]
            completed = subprocess.run(command, capture_output=True, timeout=timeout_s)
            report = json.loads(completed.stdout)
            if completed.returncode != 0 or report.get("ok") is not True:
                return {"status": "failed", "basis": f"--record-test failed: {report}"}
            timing = av_timing(ffmpeg, ffprobe, path)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
            return {"status": "failed", "basis": f"record check failed: {error}"}
    if not timing["starts_from_silence"]:
        return {"status": "failed", "basis": "decoded audio starts mid-tone, so the priming trim removes real samples", "report": report, **timing}
    if timing["audio_tail_ms"] < 0.0:
        return {"status": "failed", "basis": f"audio ends {-timing['audio_tail_ms']:.1f} ms before the video", "report": report, **timing}
    basis = f"tone onset against video start in a {frames} frame --record-test file decoded by ffmpeg; limit {av_limit_ms} ms"
    return {"status": "measured", "basis": basis, "report": report, **timing}


class RusageInfo(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in RUSAGE_V4_COUNTERS]


class MachTimebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


class Point(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class Rect(ctypes.Structure):
    _fields_ = [("origin", Point), ("size", Point)]


def mac_usage(pid):
    system = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    info = RusageInfo()
    if system.proc_pid_rusage(ctypes.c_int(pid), RUSAGE_INFO_V4, ctypes.byref(info)) != 0:
        raise OSError(ctypes.get_errno(), f"proc_pid_rusage failed for pid {pid}")
    timebase = MachTimebase()
    system.mach_timebase_info(ctypes.byref(timebase))
    return {
        "cpu_ns": (info.user_time + info.system_time) * timebase.numer / timebase.denom,
        "child_cpu_ns": (info.child_user_time + info.child_system_time) * timebase.numer / timebase.denom,
        "wakeups": info.pkg_idle_wkups + info.interrupt_wkups,
        "resident_bytes": info.resident_size,
        "footprint_bytes": info.phys_footprint,
        "instructions": info.instructions,
        "cycles": info.cycles,
    }


def windows_usage(process):
    from ctypes import wintypes

    class ProcessMemoryCountersEx(ctypes.Structure):
        _fields_ = [("cb", wintypes.DWORD), ("PageFaultCount", wintypes.DWORD)] + [
            (name, ctypes.c_size_t)
            for name in (
                "PeakWorkingSetSize", "WorkingSetSize", "QuotaPeakPagedPoolUsage", "QuotaPagedPoolUsage",
                "QuotaPeakNonPagedPoolUsage", "QuotaNonPagedPoolUsage", "PagefileUsage", "PeakPagefileUsage", "PrivateUsage",
            )
        ]

    handle = wintypes.HANDLE(int(process._handle))
    counters = ProcessMemoryCountersEx()
    counters.cb = ctypes.sizeof(counters)
    query = ctypes.windll.kernel32.K32GetProcessMemoryInfo
    query.argtypes = [wintypes.HANDLE, ctypes.c_void_p, wintypes.DWORD]
    if not query(handle, ctypes.byref(counters), counters.cb):
        raise ctypes.WinError()
    times = [wintypes.FILETIME() for _ in range(4)]
    if not ctypes.windll.kernel32.GetProcessTimes(handle, *[ctypes.byref(value) for value in times]):
        raise ctypes.WinError()
    kernel, user = (((value.dwHighDateTime << 32) | value.dwLowDateTime) * 100 for value in times[2:])
    return {"cpu_ns": kernel + user, "wakeups": None, "resident_bytes": counters.WorkingSetSize, "footprint_bytes": counters.PrivateUsage, "instructions": None, "cycles": None}


def process_tree(root_pid):
    listing = subprocess.run(["ps", "-axo", "pid=,ppid="], check=True, capture_output=True, text=True).stdout
    children = {}
    for line in listing.splitlines():
        pid, parent = (int(field) for field in line.split())
        children.setdefault(parent, []).append(pid)
    tree = [root_pid]
    for pid in tree:
        tree.extend(children.get(pid, []))
    return tree


def tree_usage(process):
    if os.name == "nt":
        return {process.pid: windows_usage(process)}
    usage = {}
    for pid in process_tree(process.pid):
        try:
            usage[pid] = mac_usage(pid)
        except OSError:
            if pid == process.pid:
                raise
    return usage


def mac_window_on_screen(pid):
    core = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    graphics = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    core.CFArrayGetCount.restype = ctypes.c_long
    core.CFArrayGetCount.argtypes = [ctypes.c_void_p]
    core.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
    core.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
    core.CFDictionaryGetValue.restype = ctypes.c_void_p
    core.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    core.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]
    core.CFRelease.argtypes = [ctypes.c_void_p]
    graphics.CGWindowListCopyWindowInfo.restype = ctypes.c_void_p
    graphics.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    graphics.CGRectMakeWithDictionaryRepresentation.restype = ctypes.c_bool
    graphics.CGRectMakeWithDictionaryRepresentation.argtypes = [ctypes.c_void_p, ctypes.POINTER(Rect)]
    keys = {name: ctypes.c_void_p.in_dll(graphics, name) for name in ("kCGWindowOwnerPID", "kCGWindowLayer", "kCGWindowBounds")}

    def number(window, key):
        value = ctypes.c_int64()
        core.CFNumberGetValue(core.CFDictionaryGetValue(window, keys[key]), 4, ctypes.byref(value))
        return value.value

    windows = graphics.CGWindowListCopyWindowInfo(1, 0)
    if not windows:
        return False
    try:
        for index in range(core.CFArrayGetCount(windows)):
            window = core.CFArrayGetValueAtIndex(windows, index)
            if number(window, "kCGWindowOwnerPID") != pid or number(window, "kCGWindowLayer") != 0:
                continue
            bounds = Rect()
            graphics.CGRectMakeWithDictionaryRepresentation(core.CFDictionaryGetValue(window, keys["kCGWindowBounds"]), ctypes.byref(bounds))
            if bounds.size.x >= WINDOW_MIN_SIDE and bounds.size.y >= WINDOW_MIN_SIDE:
                return True
        return False
    finally:
        core.CFRelease(windows)


def wait_for_window(process, started):
    if sys.platform != "darwin":
        return None
    while time.perf_counter() - started < WINDOW_TIMEOUT_S:
        if process.poll() is not None:
            raise RuntimeError(f"process exited with code {process.returncode} before showing a window")
        if mac_window_on_screen(process.pid):
            return (time.perf_counter() - started) * 1000.0
        time.sleep(0.01)
    raise RuntimeError(f"no window appeared within {WINDOW_TIMEOUT_S:.0f} s")


def stop_spawned(process):
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(TERMINATE_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()


def counter_rate(before, after, counter, elapsed):
    if any(usage[counter] is None for usage in after.values()):
        return None
    return sum(usage[counter] - (before[pid][counter] if pid in before else 0) for pid, usage in after.items()) / elapsed


def measure_idle(command, seconds, environment=None, ws_port=None):
    with tempfile.TemporaryFile() as log:
        started = time.perf_counter()
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=environment)
        try:
            window_ms = wait_for_window(process, started)
            time.sleep(IDLE_SETTLE_S)
            if process.poll() is not None:
                raise RuntimeError(f"process exited with code {process.returncode} while settling")
            before, before_at = tree_usage(process), time.perf_counter()
            time.sleep(seconds)
            if process.poll() is not None:
                raise RuntimeError(f"process exited with code {process.returncode} during the idle window")
            after, after_at = tree_usage(process), time.perf_counter()
            if ws_port is not None:
                socket.create_connection(("127.0.0.1", ws_port), WEBSOCKET_PROBE_TIMEOUT_S).close()
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            log.seek(0)
            return {"error": f"{error}; output: {log.read().decode('utf-8', errors='replace')[-400:]!r}"}
        finally:
            stop_spawned(process)
    elapsed = after_at - before_at
    common = [pid for pid in after if pid in before]
    live_cpu_ns = sum(after[pid]["cpu_ns"] - before[pid]["cpu_ns"] for pid in common)
    exited_child_cpu_ns = sum(after[pid].get("child_cpu_ns", 0.0) - before[pid].get("child_cpu_ns", 0.0) for pid in common)
    new_child_cpu_ns = sum(after[pid]["cpu_ns"] for pid in after if pid not in before)
    cpu_ns = live_cpu_ns + max(0.0, exited_child_cpu_ns) + new_child_cpu_ns
    wakeups = None
    if all(after[pid]["wakeups"] is not None for pid in common):
        wakeups = sum(after[pid]["wakeups"] - before[pid]["wakeups"] for pid in common) / elapsed
    return {
        "launch_to_window_ms": window_ms,
        "seconds": elapsed,
        "processes": len(after),
        "resident_bytes": sum(usage["resident_bytes"] for usage in after.values()),
        "footprint_bytes": sum(usage["footprint_bytes"] for usage in after.values()),
        "cpu_pct_one_core": cpu_ns / 1e9 / elapsed * 100.0,
        "wakeups_per_sec": wakeups,
        "instructions_per_sec": counter_rate(before, after, "instructions", elapsed),
        "cycles_per_sec": counter_rate(before, after, "cycles", elapsed),
    }


def file_stamps(root):
    return {str(path): (path.stat().st_size, path.stat().st_mtime_ns) for path in walk_files(root)} if root.is_dir() else {}


def seed_obs_config(home, version):
    config = home.joinpath(*OBS_CONFIG_PARTS)
    config.mkdir(parents=True)
    major, minor, patch = (int(part) for part in version.split(".")[:3])
    packed = (major << 24) | (minor << 16) | patch
    (config / "global.ini").write_text(f"[General]\nEnableAutoUpdates=false\nMacOSPermissionsDialogLastShown=1\nLastVersion={packed}\n")
    (config / "user.ini").write_text("[General]\nPre19Defaults=false\nPre21Defaults=false\nPre23Defaults=false\nPre24.1Defaults=false\nFirstRun=true\n")


def measure_obs_idle(obs, seconds):
    if sys.platform != "darwin":
        return {"error": "OBS profile isolation is implemented for macOS only"}
    if not obs["installed"]:
        return {"error": "OBS is not installed"}
    running = subprocess.run(["ps", "-axo", "comm="], check=True, capture_output=True, text=True).stdout.splitlines()
    if any(name.endswith("/" + str(MAC_OBS_BINARY)) for name in running):
        return {"error": "OBS is already running; it was left untouched"}
    root = Path(obs["path"])
    with (root / "Contents" / "Info.plist").open("rb") as handle:
        version = plistlib.load(handle)["CFBundleShortVersionString"]
    owner_config = Path.home().joinpath(*OBS_CONFIG_PARTS)
    stamps = file_stamps(owner_config)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        home = Path(folder)
        seed_obs_config(home, version)
        environment = {**os.environ, "HOME": str(home), "CFFIXED_USER_HOME": str(home)}
        result = measure_idle([str(root / MAC_OBS_BINARY), *OBS_ARGUMENTS], seconds, environment)
        isolated = any(home.joinpath(*OBS_CONFIG_PARTS, "logs").glob("*"))
    result["version"] = version
    if file_stamps(owner_config) != stamps:
        result["error"] = "the owner's OBS configuration changed during the run"
    elif not isolated and "error" not in result:
        result["error"] = "OBS did not write its log into the isolated home, so isolation is unproven"
    return result


def format_idle_cell(idle, key, scale):
    summary = idle.get("summary", {})
    if key in summary and int(idle.get("runs", 1)) > 1:
        stats = summary[key]
        return f"{format_number(stats['median'] * scale)} ({format_number(stats['min'] * scale)} to {format_number(stats['max'] * scale)})"
    value = idle.get(key)
    return "-" if value is None else format_number(value * scale)


def comparison_table(obs_idle, app_idle):
    idle_runs = int(app_idle.get("runs", 1))
    header_suffix = f" ({idle_runs} alternating runs)" if idle_runs > 1 else " (1 run)"
    lines = [f"| Idle window{header_suffix} | OBS Studio {obs_idle.get('version', '')} | Bloody-OBS | Bloody-OBS / OBS |", "|---|---:|---:|---:|"]
    for label, key, scale in IDLE_ROWS:
        theirs, ours = obs_idle.get(key), app_idle.get(key)
        cells = [format_idle_cell(obs_idle, key, scale), format_idle_cell(app_idle, key, scale)]
        ratio = "-" if not theirs or ours is None else format_number(ours / theirs)
        lines.append(f"| {label} | {cells[0]} | {cells[1]} | {ratio} |")
    for name, result in (("OBS Studio", obs_idle), ("Bloody-OBS", app_idle)):
        if "error" in result:
            lines.append(f"\n{name}: {result['error']}")
    return "\n".join(lines)


def idle_table(columns):
    lines = [f"| Idle window | {' | '.join(f'{name} ({idle.get('runs', 1)} runs)' for name, idle in columns)} |", f"|---|{'---:|' * len(columns)}"]
    for label, key, scale in IDLE_ROWS:
        lines.append(f"| {label} | {' | '.join(format_idle_cell(idle, key, scale) for _, idle in columns)} |")
    lines.extend(f"\n{name}: {idle['error']}" for name, idle in columns if "error" in idle)
    return "\n".join(lines)


def format_number(value):
    return f"{value:.3f}".rstrip("0").rstrip(".")


def disk_table(obs, gate_bytes, app_bytes=None):
    own_binaries = [("Bloody-OBS gate binary (MB)", gate_bytes)]
    if app_bytes is not None:
        own_binaries.insert(0, ("Bloody-OBS app binary (MB)", app_bytes))
    headers = ["Component", "OBS Studio (MB)"] + [header for header, _ in own_binaries]
    lines = [f"| {' | '.join(headers)} |", f"|---|{'---:|' * (len(headers) - 1)}"]
    for component in OBS_COMPONENTS:
        cells = [OBS_LABELS[component], f"{obs['bytes'][component] / BYTES_PER_MB:.1f}" if obs["installed"] else "not installed"]
        for _, own_bytes in own_binaries:
            if component == "total":
                cells.append(f"{own_bytes / BYTES_PER_MB:.2f}")
            elif component == "other":
                cells.append("-")
            else:
                cells.append("0 (not linked)")
        lines.append(f"| {' | '.join(cells)} |")
    return "\n".join(lines)


def budget_table(rows):
    lines = ["| Budget | Limit | Median (min to max) | Status | Basis |", "|---|---:|---|---|---|"]
    for row in rows:
        if "median" in row:
            observed = f"{format_number(row['median'])} ({format_number(row['min'])} to {format_number(row['max'])})"
        else:
            observed = "-"
        lines.append(f"| {row['phase']}.{row['budget']} | {format_number(row['limit'])} | {observed} | {row['status']} | {row['basis']} |")
    return "\n".join(lines)


def parse_arguments():
    parser = argparse.ArgumentParser(description="Compare Bloody-OBS performance gates and disk size against OBS Studio.")
    parser.add_argument("--gate-bin", required=True, type=Path, help="built bobs.gate binary")
    parser.add_argument("--app-bin", type=Path, help="built bloody-obs app binary")
    parser.add_argument("--app-bundle", type=Path, help="built macOS Bloody-OBS.app directory")
    parser.add_argument("--windows-bundle", type=Path, help="built Windows portable bundle directory or archive")
    parser.add_argument("--runs", type=int, default=5, help="number of gate runs")
    parser.add_argument("--long-jitter", action="store_true", help="run the gate clock check for 3600 ticks")
    parser.add_argument("--record-check", action="store_true", help="record a short file with --app-bin and measure A/V offset with ffmpeg")
    parser.add_argument("--record-frames", type=int, default=RECORD_CHECK_FRAMES, help="frame count for --record-check")
    parser.add_argument("--app-idle-seconds", type=float, default=0.0, help="measure the idle --app-bin window for this many seconds")
    parser.add_argument("--idle-runs", type=int, default=None, help="number of alternating idle comparison runs (defaults to --runs)")
    parser.add_argument("--compare-obs", action="store_true", help="also measure an idle OBS window with an isolated profile")
    parser.add_argument("--ws-idle", action="store_true", help="also measure the idle --app-bin window while its websocket server listens on a free port")
    arguments = parser.parse_args()
    if arguments.runs < 1:
        parser.error("--runs must be at least 1")
    if arguments.idle_runs is not None and arguments.idle_runs < 1:
        parser.error("--idle-runs must be at least 1")
    if arguments.record_frames < 1:
        parser.error("--record-frames must be at least 1")
    if arguments.app_bin is None and (arguments.record_check or arguments.app_idle_seconds > 0 or arguments.compare_obs):
        parser.error("--record-check, --app-idle-seconds and --compare-obs need --app-bin")
    if arguments.compare_obs and arguments.app_idle_seconds <= 0:
        parser.error("--compare-obs needs --app-idle-seconds above 0")
    if arguments.ws_idle and (arguments.app_bin is None or arguments.app_idle_seconds <= 0):
        parser.error("--ws-idle needs --app-bin and --app-idle-seconds above 0")
    if not arguments.gate_bin.is_file():
        parser.error(f"gate binary not found: {arguments.gate_bin}")
    if arguments.app_bin is not None and not arguments.app_bin.is_file():
        parser.error(f"app binary not found: {arguments.app_bin}")
    if arguments.app_bundle is not None and not arguments.app_bundle.exists():
        parser.error(f"app bundle not found: {arguments.app_bundle}")
    if arguments.windows_bundle is not None and not arguments.windows_bundle.exists():
        parser.error(f"windows bundle not found: {arguments.windows_bundle}")
    return arguments


def main():
    arguments = parse_arguments()
    gate_bin = arguments.gate_bin.resolve()
    with BUDGETS_PATH.open("rb") as handle:
        budgets = tomllib.load(handle)
    obs = measure_obs()
    gate_bytes = gate_bin.stat().st_size
    app_bin = None if arguments.app_bin is None else arguments.app_bin.resolve()
    app_bytes = None if app_bin is None else app_bin.stat().st_size
    app_bundle_bytes = None if arguments.app_bundle is None else directory_bytes(arguments.app_bundle.resolve())
    windows_bundle_bytes = None if arguments.windows_bundle is None else directory_bytes(arguments.windows_bundle.resolve())
    ticks = 3600 if arguments.long_jitter else 60
    runs = [run_gate_once(gate_bin, arguments.long_jitter) for _ in range(arguments.runs)]
    record = measure_record(app_bin, budgets["phase1"]["av_offset_ms_max"], arguments.record_frames) if arguments.record_check else None
    idle_runs = arguments.runs if arguments.idle_runs is None else arguments.idle_runs
    if arguments.app_idle_seconds > 0:
        app_idle, obs_idle = measure_idle_series(app_bin, obs, arguments.app_idle_seconds, idle_runs, arguments.compare_obs)
    else:
        app_idle, obs_idle = None, None
    app_ws_idle = measure_ws_idle_series(app_bin, arguments.app_idle_seconds, idle_runs) if arguments.ws_idle else None
    rows = evaluate_budgets(budgets, runs, gate_bytes, app_bytes, app_measurements(app_idle, record, app_bundle_bytes, windows_bundle_bytes), ticks)
    passed = all(run["exit_code"] == 0 and run["report"].get("all_gates_passed") is True for run in runs) and not any(row["status"] == "fail" for row in rows)
    passed = passed and "error" not in (obs_idle or {}) and "error" not in (app_ws_idle or {})
    report = {
        "platform": {"system": platform.system(), "machine": platform.machine(), "logical_cpus": os.cpu_count()},
        "load_average": list(os.getloadavg()) if hasattr(os, "getloadavg") else None,
        "runs": arguments.runs,
        "obs": obs,
        "bloody_obs": {"gate_binary_bytes": gate_bytes, "app_binary_bytes": app_bytes, "macos_bundle_bytes": app_bundle_bytes, "windows_bundle_bytes": windows_bundle_bytes},
        "process": {
            "first_run_wall_ms": runs[0]["wall_ms"],
            "wall_ms": summarize([run["wall_ms"] for run in runs]),
            "peak_rss_bytes": summarize([run["peak_rss_bytes"] for run in runs]),
            "exit_codes": [run["exit_code"] for run in runs],
        },
        "metrics": summarize_metrics(runs),
        "record_check": record,
        "app_idle": app_idle,
        "obs_idle": obs_idle,
        "failed_gates": sorted({name for run in runs for name in run["report"].get("failed_gates", [])}),
        "gate_errors": sorted({run["report"]["error"] for run in runs if "error" in run["report"]}),
        "budgets": rows,
        "all_passed": passed,
    }
    if app_ws_idle is not None:
        report["app_ws_idle"] = app_ws_idle
    print(json.dumps(report, indent=2), flush=True)
    print(disk_table(obs, gate_bytes, app_bytes), file=sys.stderr)
    print(file=sys.stderr)
    print(budget_table(rows), file=sys.stderr)
    if obs_idle is not None:
        print(file=sys.stderr)
        print(comparison_table(obs_idle, app_idle), file=sys.stderr)
    app_columns = [(name, idle) for name, idle in (("Bloody-OBS", app_idle), ("Bloody-OBS, websocket on", app_ws_idle)) if idle is not None]
    if app_ws_idle is not None or (app_idle is not None and obs_idle is None):
        print(file=sys.stderr)
        print(idle_table(app_columns), file=sys.stderr)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
