#!/usr/bin/env python3
"""Run Apple test suites (or iOS UI tests alone) concurrently on a local Mac."""

from __future__ import annotations

import argparse
import concurrent.futures
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
import ui_test_shards


ROOT = SCRIPTS_DIR.parent
PROJECT = ROOT / "Pomodorough.xcodeproj"
XCCONFIG = ROOT / "Supporting" / "OptimizedTests.xcconfig"
IOS_UNIT_WEIGHT_SECONDS = 90
PREFERRED_DEVICE_ORDER = (
    "iPhone 17",
    "iPhone 18 Pro",
    "iPhone 17e",
    "iPhone 18 Pro Max",
    "iPhone Air",
    "iPhone 16 Pro",
    "iPhone 16",
    "iPhone 16e",
)
SE_DEVICE_TYPE_NAME = "iPhone SE (3rd generation)"
SE_WORKER_PREFIX = "Pomodorough-UI-SE-"
WORKER_PREFIX = "Pomodorough-UI-Worker-"


def _simctl_json(*args: str) -> dict:
    raw = subprocess.check_output(["xcrun", "simctl", *args, "--json"])
    return json.loads(raw)


def _available_ios_runtimes() -> list[dict]:
    runtimes = [
        r for r in _simctl_json("list", "runtimes")["runtimes"]
        if r.get("isAvailable", True) and "iOS" in r.get("name", "")
    ]
    runtimes.sort(
        key=lambda r: tuple(int(p) for p in re.findall(r"\d+", r.get("version", "0"))),
        reverse=True,
    )
    return runtimes


def resolve_ios_runtime_prefix(requested: str | None, only_ios_ui: bool) -> str | None:
    """Prefer iOS 18.x for fast multi-simulator local UI runs when installed."""
    if requested == "latest":
        return None
    if requested:
        return requested
    if only_ios_ui and any(r.get("version", "").startswith("18.") for r in _available_ios_runtimes()):
        return "18."
    return None


def _select_ios_runtime_and_device_type(
    runtime_prefix: str | None = None, prefer_se: bool = False
) -> tuple[str, str]:
    """Return (runtime_id, device_type_id) for the selected or newest non-Duo iOS runtime."""
    runtimes = _available_ios_runtimes()
    if runtime_prefix:
        runtimes = [r for r in runtimes if r.get("version", "").startswith(runtime_prefix)]
    if prefer_se:
        for runtime in runtimes:
            for dtype in runtime.get("supportedDeviceTypes", []):
                if dtype.get("name") == SE_DEVICE_TYPE_NAME:
                    return runtime["identifier"], dtype["identifier"]
    for runtime in runtimes:
        for dtype in runtime.get("supportedDeviceTypes", []):
            if dtype.get("name") in PREFERRED_DEVICE_ORDER:
                return runtime["identifier"], dtype["identifier"]
    for runtime in runtimes:
        for dtype in runtime.get("supportedDeviceTypes", []):
            if "iPhone" in dtype.get("name", "") and "Duo" not in dtype.get("name", ""):
                return runtime["identifier"], dtype["identifier"]
    raise RuntimeError(f"No available iOS runtime matching {runtime_prefix!r} with an iPhone device type found")


def _device_sort_key(device: dict) -> tuple[int, str]:
    name = device["name"]
    try:
        rank = PREFERRED_DEVICE_ORDER.index(name)
    except ValueError:
        rank = len(PREFERRED_DEVICE_ORDER)
    return (rank, name)


def _pick_homogeneous_se_destinations(count: int, runtime_id: str, device_type_id: str) -> list[str]:
    devices = [
        d for d in _simctl_json("list", "devices", "available")["devices"].get(runtime_id, [])
        if d.get("isAvailable", True)
    ]
    by_name = {d["name"]: d["udid"] for d in devices}
    udids: list[str] = []
    for index in range(1, count + 1):
        name = f"{SE_WORKER_PREFIX}{index}"
        udid = by_name.get(name)
        if not udid:
            udid = subprocess.check_output(
                ["xcrun", "simctl", "create", name, device_type_id, runtime_id],
                text=True,
            ).strip()
        udids.append(udid)
    return [f"platform=iOS Simulator,id={udid}" for udid in udids]


def pick_ios_destinations(
    count: int, runtime_prefix: str | None = None, prefer_se: bool = False
) -> list[str]:
    """Return `count` available non-Duo iPhone simulator destinations on the chosen iOS runtime."""
    runtime_id, device_type_id = _select_ios_runtime_and_device_type(runtime_prefix, prefer_se=prefer_se)
    if prefer_se and "SE" in device_type_id:
        return _pick_homogeneous_se_destinations(count, runtime_id, device_type_id)
    devices = [
        d for d in _simctl_json("list", "devices", "available")["devices"].get(runtime_id, [])
        if d.get("isAvailable", True)
        and "iPhone" in d["name"]
        and "Duo" not in d["name"]
    ]
    devices.sort(key=_device_sort_key)
    udids = [d["udid"] for d in devices[:count]]
    worker_index = 1
    while len(udids) < count:
        name = f"{WORKER_PREFIX}{worker_index}"
        worker_index += 1
        udid = subprocess.check_output(
            ["xcrun", "simctl", "create", name, device_type_id, runtime_id],
            text=True,
        ).strip()
        udids.append(udid)
    return [f"platform=iOS Simulator,id={udid}" for udid in udids[:count]]


def pick_watch_destination() -> str | None:
    devices = _simctl_json("list", "devices", "available")["devices"]
    for runtime in sorted((r for r in devices if "watchOS-" in r), reverse=True):
        for device in devices[runtime]:
            if device.get("isAvailable", True) and "40mm" in device["name"]:
                return f"platform=watchOS Simulator,id={device['udid']}"
    return None


def find_xctestrun(derived_data: Path) -> Path:
    products = derived_data / "ios" / "Build" / "Products"
    matches = sorted(products.glob("Pomodorough-iOS_iphonesimulator*.xctestrun"), key=lambda p: p.stat().st_mtime)
    if not matches:
        raise FileNotFoundError(f"No .xctestrun found under {products}")
    return matches[-1]


def run_step(name: str, command: list[str], log_dir: Path) -> tuple[str, int, float, Path]:
    started = time.monotonic()
    log_path = log_dir / f"{name}.log"
    with log_path.open("w", encoding="utf-8") as handle:
        result = subprocess.run(command, cwd=ROOT, stdout=handle, stderr=subprocess.STDOUT, check=False)
    return name, result.returncode, time.monotonic() - started, log_path


def run_sequence(
    steps: list[tuple[str, list[str]]], log_dir: Path
) -> list[tuple[str, int, float, Path]]:
    return [run_step(name, command, log_dir) for name, command in steps]


def xcodebuild_base(
    scheme: str, destination: str, derived_data: Path, source_packages: Path
) -> list[str]:
    cmd = [
        "xcodebuild",
        "-project", str(PROJECT),
        "-scheme", scheme,
        "-destination", destination,
        "-derivedDataPath", str(derived_data),
        "-clonedSourcePackagesDirPath", str(source_packages),
        "-xcconfig", str(XCCONFIG),
        "CODE_SIGNING_ALLOWED=NO",
        "SWIFT_SUPPRESS_WARNINGS=NO",
    ]
    if (source_packages / "workspace-state.json").exists():
        cmd.append("-disableAutomaticPackageResolution")
    return cmd


def xctestrun_command(
    xctestrun: Path, destination: str, extra: list[str], result_bundle: Path | None = None
) -> list[str]:
    cmd = [
        "xcodebuild",
        "test-without-building",
        "-xctestrun", str(xctestrun),
        "-destination", destination,
    ]
    if result_bundle is not None:
        if result_bundle.exists():
            shutil.rmtree(result_bundle)
        result_bundle.parent.mkdir(parents=True, exist_ok=True)
        cmd.extend(["-resultBundlePath", str(result_bundle)])
    cmd.extend(extra)
    return cmd


def default_ui_shards(only_ios_ui: bool, runtime_prefix: str | None) -> int:
    """Choose shard count by runtime and host RAM to avoid simulator contention."""
    if not only_ios_ui:
        return 2
    try:
        mem_bytes = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"], text=True).strip())
    except (OSError, ValueError, subprocess.SubprocessError):
        mem_bytes = 16 * 1024**3
    high_mem = mem_bytes >= 24 * 1024**3
    if runtime_prefix and runtime_prefix.startswith("18"):
        return 3 if high_mem else 2
    return 2 if high_mem else 1


def build_ui_only_lanes(
    derived_data: Path, xctestrun: Path, ios_dests: list[str], ui_shards: int
) -> list[list[tuple[str, list[str]]]]:
    """Pack only PomodoroughUITests across available iOS simulators."""
    shard_count = max(1, min(ui_shards, len(ios_dests)))
    shards = ui_test_shards.plan_shards(shard_count)
    results_dir = derived_data / "results"
    return [
        [(
            f"ios-ui-shard-{index + 1}",
            xctestrun_command(
                xctestrun,
                ios_dests[index],
                [f"-only-testing:{s}" for s in shards[index]],
                result_bundle=results_dir / f"ios-ui-shard-{index + 1}.xcresult",
            ),
        )]
        for index in range(shard_count)
    ]


def build_lanes(
    derived_data: Path,
    source_packages: Path,
    xctestrun: Path,
    ios_dests: list[str],
    watch_dest: str | None,
    ui_shards: int,
    skip_ui: bool,
) -> list[list[tuple[str, list[str]]]]:
    """Pack suites into concurrent lanes using pre-built .xctestrun (no build.db contention)."""
    ios_unit = ("ios-unit", xctestrun_command(xctestrun, ios_dests[0], ["-skip-testing:PomodoroughUITests"]))
    lanes: list[list[tuple[str, list[str]]]] = [
        [("scripts", [sys.executable, str(ROOT / "scripts" / "run_script_tests.py")])],
        [
            ("macos-commands", xcodebuild_base("Pomodorough-macOS-Commands", "platform=macOS", derived_data / "mac", source_packages) + ["test"]),
            ("macos-unit", xcodebuild_base("Pomodorough-macOS", "platform=macOS", derived_data / "mac", source_packages) + ["test"]),
        ],
    ]
    if watch_dest:
        lanes.append([(
            "watchos",
            xcodebuild_base("Pomodorough-watchOS", watch_dest, derived_data / "watch", source_packages) + ["test"],
        )])
    if skip_ui:
        lanes.append([ios_unit])
        return lanes
    shard_count = max(1, min(ui_shards, len(ios_dests)))
    initial_loads = [IOS_UNIT_WEIGHT_SECONDS] + [0] * (shard_count - 1)
    shards = ui_test_shards.plan_shards(shard_count, initial_loads=initial_loads)
    lanes.append([
        ios_unit,
        ("ios-ui-shard-1", xctestrun_command(xctestrun, ios_dests[0], [f"-only-testing:{s}" for s in shards[0]])),
    ])
    for index in range(1, shard_count):
        lanes.append([(
            f"ios-ui-shard-{index + 1}",
            xctestrun_command(xctestrun, ios_dests[index], [f"-only-testing:{s}" for s in shards[index]]),
        )])
    return lanes


def _extract_udids(destinations: list[str]) -> list[str]:
    return [d.split(",id=", 1)[1] for d in destinations if ",id=" in d]


def preboot_destinations(destinations: list[str]) -> list[str]:
    """Kick off simulator boots asynchronously so they warm up during build."""
    udids = _extract_udids(destinations)
    for udid in udids:
        subprocess.Popen(
            ["xcrun", "simctl", "boot", udid],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    return udids


def wait_for_simulators(udids: list[str]) -> None:
    """Wait concurrently until every booted simulator reaches bootstatus ready."""
    if not udids:
        return
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(udids)) as pool:
        futures = [
            pool.submit(
                subprocess.run,
                ["xcrun", "simctl", "bootstatus", udid, "-b"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            for udid in udids
        ]
        for future in futures:
            future.result()


def summarize_log(log_path: Path) -> str:
    """Extract compact pass/fail/skip counts from an xcodebuild test log."""
    text = log_path.read_text(encoding="utf-8", errors="replace")
    passed = len(re.findall(r"Test Case '-\[PomodoroughUITests\.[^\]]+\]' passed ", text))
    failed = len(re.findall(r"Test Case '-\[PomodoroughUITests\.[^\]]+\]' failed ", text))
    skipped = len(re.findall(r"Test Case '-\[PomodoroughUITests\.[^\]]+\]' skipped ", text))
    if passed or failed or skipped:
        return f"pass={passed} fail={failed} skip={skipped}"
    return ""


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--derived-data", type=Path, default=Path("/tmp/pomodorough-dd"))
    parser.add_argument("--ui-shards", type=int, default=None, help="Method-balanced UI shards on distinct simulators")
    parser.add_argument(
        "--ios-runtime",
        default=None,
        help="iOS runtime version prefix (e.g. 18, 27, or latest); --only-ios-ui prefers 18.x when installed",
    )
    parser.add_argument("--only-ios-ui", action="store_true", help="Run only PomodoroughUITests shards")
    parser.add_argument("--skip-ui", action="store_true")
    parser.add_argument("--skip-build", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    runtime_prefix = resolve_ios_runtime_prefix(args.ios_runtime, args.only_ios_ui)
    ui_shards = args.ui_shards if args.ui_shards is not None else default_ui_shards(args.only_ios_ui, runtime_prefix)
    prefer_se = bool(args.only_ios_ui and runtime_prefix and runtime_prefix.startswith("18"))
    log_dir = args.derived_data / "logs"
    log_dir.mkdir(parents=True, exist_ok=True)
    ios_dests = pick_ios_destinations(max(1, ui_shards), runtime_prefix=runtime_prefix, prefer_se=prefer_se)
    watch_dest = None if args.only_ios_ui else pick_watch_destination()
    started = time.monotonic()

    booted_udids: list[str] = []
    if not args.skip_ui or args.only_ios_ui:
        booted_udids.extend(preboot_destinations(ios_dests))
    if watch_dest:
        booted_udids.extend(preboot_destinations([watch_dest]))

    source_packages = args.derived_data / "ios" / "SourcePackages"
    if not args.skip_build:
        build_extra = ["-only-testing:PomodoroughUITests"] if args.only_ios_ui else []
        build_cmd = xcodebuild_base(
            "Pomodorough-iOS", "generic/platform=iOS Simulator", args.derived_data / "ios", source_packages
        ) + [*build_extra, "build-for-testing"]
        name, rc, dt, log_path = run_step("ios-build-for-testing", build_cmd, log_dir)
        print(f"{name:22s} rc={rc}  {dt:6.1f}s  ({log_path})", flush=True)
        if rc != 0:
            return rc

    wait_for_simulators(booted_udids)
    xctestrun = find_xctestrun(args.derived_data)
    lanes = (
        build_ui_only_lanes(args.derived_data, xctestrun, ios_dests, ui_shards)
        if args.only_ios_ui
        else build_lanes(args.derived_data, source_packages, xctestrun, ios_dests, watch_dest, ui_shards, args.skip_ui)
    )
    failures = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(lanes)) as pool:
        futures = [pool.submit(run_sequence, lane, log_dir) for lane in lanes]
        for future in concurrent.futures.as_completed(futures):
            for name, rc, dt, log_path in future.result():
                status = "PASS" if rc == 0 else f"FAIL(rc={rc})"
                summary = summarize_log(log_path)
                extra = f"  [{summary}]" if summary else ""
                print(f"{name:22s} {status:12s} {dt:6.1f}s{extra}  ({log_path})", flush=True)
                if rc != 0:
                    failures += 1

    print(f"Total wall time: {time.monotonic() - started:.1f}s", flush=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
