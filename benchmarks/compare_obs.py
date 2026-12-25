#!/usr/bin/env python3
import argparse
import json
import os
import platform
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
SCOPED_PHASES = ("phase0", "phase1", "phase2")
OBS_COMPONENTS = ("cef", "ffmpeg_x264", "qt", "other", "total")
OBS_LABELS = {"cef": "CEF (browser)", "ffmpeg_x264": "FFmpeg + x264", "qt": "Qt", "other": "Other", "total": "Total"}
FFMPEG_PREFIXES = ("libav", "libsw", "libx264", "libpostproc", "avcodec", "avdevice", "avfilter", "avformat", "avutil", "swresample", "swscale", "postproc", "x264")
QT_PLUGIN_DIRS = ("platforms", "styles", "imageformats", "iconengines")
WINDOWS_CEF_NAMES = ("libcef", "chrome_elf", "icudtl", "snapshot_blob", "v8_context_snapshot", "obs-browser", "libegl", "libglesv2", "vk_swiftshader", "vulkan-1")

GATE_BUDGETS = {
    "readback_bytes_max": ("host_readback_bytes", 1.0, "live GPU submit of 60 canvas frames on the host; no encoder or preview pass"),
    "submit_interval_p99_jitter_ms_max": ("host_clock_jitter_p99_ns", 1e-6, "host clock over 60 ticks with a live GPU canvas submit on each tick"),
    "warm_tick_heap_allocs_max": ("warm_render_tick_allocs", 1.0, "render tick over Gfx.Sim"),
    "snapshot_link_p99_us_max": ("snapshot_link_p99_ns", 1e-3, "publish plus receive on one thread"),
    "audio_quantum_p99_ms_max": ("audio_quantum_p99_ns", 1e-6, "6 strips, 4 filters each, 6 tracks"),
    "audio_heap_allocs_max": ("audio_quantum_allocs", 1.0, "1000 warm quanta"),
    "audio_xruns_max": ("audio_underruns", 1.0, "jitter buffer underruns, no audio device"),
}

NOT_MEASURED_REASONS = {
    "static_ui_wakeups_per_sec_max": "not measured by this script",
    "idle_cpu_pct_one_core_max": "not measured by this script",
    "dropped_frames_max": "not measured by this script",
    "av_offset_ms_max": "not measured by this script",
    "capture_to_encode_p50_ms_max": "not measured by this script",
    "cpu_ratio_vs_obs_max": "OBS is not run by this script",
    "rss_ratio_vs_obs_max": "OBS is not run by this script",
    "browser_restart_recovery_s_max": "not measured by this script",
    "macos_bundle_mb_max": "no app bundle yet",
    "windows_base_mb_max": "no Windows package yet",
    "browser_handoff_p99_ms_max": "not measured by this script",
}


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
    query.argtypes = [wintypes.HANDLE, ctypes.POINTER(ProcessMemoryCounters), wintypes.DWORD]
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


def run_gate_once(gate_bin):
    with tempfile.TemporaryFile() as captured:
        started = time.perf_counter()
        process = subprocess.Popen([str(gate_bin)], cwd=REPO_ROOT, stdout=captured)
        watchdog = threading.Timer(GATE_TIMEOUT_S, process.kill)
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
        return {"status": "fail", "limit": limit, "reason": "a gate run did not report this value"}
    return {"status": "pass" if max(values) <= limit else "fail", "limit": limit, **summarize(values)}


def evaluate_budgets(budgets, runs, gate_bytes, app_bytes=None):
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
                metric, scale, basis = GATE_BUDGETS[key]
                values = [run["report"][metric] * scale for run in runs if metric in run["report"]]
                row = {**judge(limit, values, len(runs)), "basis": basis}
            elif key in proxies:
                values, basis = proxies[key]
                row = {**judge(limit, values, len(runs)), "basis": basis}
            elif phase in SCOPED_PHASES:
                row = {"status": "not_measured", "limit": limit, "basis": NOT_MEASURED_REASONS.get(key, "no measurement defined")}
            else:
                continue
            rows.append({"phase": phase, "budget": key, **row})
    return rows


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
    parser.add_argument("--runs", type=int, default=5, help="number of gate runs")
    arguments = parser.parse_args()
    if arguments.runs < 1:
        parser.error("--runs must be at least 1")
    if not arguments.gate_bin.is_file():
        parser.error(f"gate binary not found: {arguments.gate_bin}")
    if arguments.app_bin is not None and not arguments.app_bin.is_file():
        parser.error(f"app binary not found: {arguments.app_bin}")
    return arguments


def main():
    arguments = parse_arguments()
    gate_bin = arguments.gate_bin.resolve()
    with BUDGETS_PATH.open("rb") as handle:
        budgets = tomllib.load(handle)
    obs = measure_obs()
    gate_bytes = gate_bin.stat().st_size
    app_bytes = None if arguments.app_bin is None else arguments.app_bin.stat().st_size
    runs = [run_gate_once(gate_bin) for _ in range(arguments.runs)]
    rows = evaluate_budgets(budgets, runs, gate_bytes, app_bytes)
    passed = all(run["exit_code"] == 0 and run["report"].get("all_gates_passed") is True for run in runs) and not any(row["status"] == "fail" for row in rows)
    report = {
        "platform": {"system": platform.system(), "machine": platform.machine(), "logical_cpus": os.cpu_count()},
        "load_average": list(os.getloadavg()) if hasattr(os, "getloadavg") else None,
        "runs": arguments.runs,
        "obs": obs,
        "bloody_obs": {"gate_binary_bytes": gate_bytes, "app_binary_bytes": app_bytes},
        "process": {
            "first_run_wall_ms": runs[0]["wall_ms"],
            "wall_ms": summarize([run["wall_ms"] for run in runs]),
            "peak_rss_bytes": summarize([run["peak_rss_bytes"] for run in runs]),
            "exit_codes": [run["exit_code"] for run in runs],
        },
        "metrics": summarize_metrics(runs),
        "failed_gates": sorted({name for run in runs for name in run["report"].get("failed_gates", [])}),
        "gate_errors": sorted({run["report"]["error"] for run in runs if "error" in run["report"]}),
        "budgets": rows,
        "all_passed": passed,
    }
    print(json.dumps(report, indent=2), flush=True)
    print(disk_table(obs, gate_bytes, app_bytes), file=sys.stderr)
    print(file=sys.stderr)
    print(budget_table(rows), file=sys.stderr)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
