#!/usr/bin/env python3
"""Run Apple CI checks on a fleet Mac (e.g. via fleet-run fuckingm1)."""

from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import time

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
import run_fast_tests


ROOT = SCRIPTS_DIR.parent
DEFAULT_DERIVED_DATA = ROOT / ".derivedData" / "fleet-ci"
PROJECT = ROOT / "Pomodorough.xcodeproj"
SHARED_CORE_DIR = ROOT / "Resources" / "SharedCore"
MAIN_REPOSITORY = "https://github.com/Pomodoro-Everywhere/pomodorough-apple.git"
UI_PATHS = ("Sources/Views/", "UITests/", "Resources/Localizable.xcstrings", "Resources/Assets.xcassets/")
PACKAGE_LOCK = PROJECT / "project.xcworkspace" / "xcshareddata" / "swiftpm" / "Package.resolved"


def contract_steps() -> list[tuple[str, list[str]]]:
    py = sys.executable
    return [
        ("check-docs", [py, str(SCRIPTS_DIR / "check_docs.py")]),
        ("script-tests", [py, str(SCRIPTS_DIR / "run_script_tests.py")]),
        ("interface-contract", [py, str(SCRIPTS_DIR / "check_interface_contract.py")]),
        ("protocol-fixture", [py, str(SCRIPTS_DIR / "check_protocol_fixture.py")]),
        ("workflow-pins", [py, str(SCRIPTS_DIR / "check_workflow_pins.py")]),
    ]


def project_dirty_details(project: Path = PROJECT) -> str:
    diff = subprocess.run(
        ["git", "diff", "--exit-code", "--", str(project)],
        cwd=ROOT, capture_output=True, text=True,
    )
    untracked = subprocess.run(
        ["git", "ls-files", "--others", "--exclude-standard", "--", str(project)],
        cwd=ROOT, capture_output=True, text=True,
    ).stdout.strip()
    parts = [part for part in ((diff.stdout + diff.stderr).strip(), untracked) if part]
    if diff.returncode != 0 or untracked:
        return "\n".join(parts) or f"dirty {project}"
    return ""


def verify_xcodegen_idempotence() -> tuple[str, int, float, str]:
    started = time.monotonic()
    if shutil.which("xcodegen") is None:
        return "xcodegen-check", 1, time.monotonic() - started, "xcodegen not found in PATH"
    pre_dirty = project_dirty_details()
    if pre_dirty:
        return "xcodegen-check", 1, time.monotonic() - started, (
            f"Refusing to run xcodegen over uncommitted {PROJECT.name} changes:\n{pre_dirty}"
        )
    preserved_lock = PACKAGE_LOCK.read_bytes() if PACKAGE_LOCK.is_file() else None
    gen = subprocess.run(["xcodegen", "generate"], cwd=ROOT, capture_output=True, text=True)
    if gen.returncode != 0:
        return "xcodegen-check", gen.returncode, time.monotonic() - started, (gen.stdout + gen.stderr).strip()
    if preserved_lock is not None and not PACKAGE_LOCK.is_file():
        PACKAGE_LOCK.parent.mkdir(parents=True, exist_ok=True)
        PACKAGE_LOCK.write_bytes(preserved_lock)
    post_dirty = project_dirty_details()
    if post_dirty:
        subprocess.run(["git", "checkout", "--", str(PROJECT)], cwd=ROOT, check=False)
        subprocess.run(["git", "clean", "-fdq", "--", str(PROJECT)], cwd=ROOT, check=False)
        return "xcodegen-check", 1, time.monotonic() - started, post_dirty
    return "xcodegen-check", 0, time.monotonic() - started, ""


def sync_package_cache(derived_data: Path, package_lock: Path = PACKAGE_LOCK) -> bool:
    """Drop cached workspace-state.json when Package.resolved changes across runs."""
    if not package_lock.is_file():
        return False
    pkgs = derived_data / "SourcePackages"
    stamp = pkgs / ".package-resolved.sha256"
    state = pkgs / "workspace-state.json"
    digest = hashlib.sha256(package_lock.read_bytes()).hexdigest()
    if stamp.is_file() and stamp.read_text(encoding="utf-8").strip() == digest:
        return False
    changed = False
    if state.exists():
        state.unlink()
        changed = True
    pkgs.mkdir(parents=True, exist_ok=True)
    stamp.write_text(digest + "\n", encoding="utf-8")
    return changed


def branch_changes() -> list[str] | None:
    """Files this branch changes since it left main, or None when that is unknown.

    The fleet checkout holds only the commit under test, so main is fetched.
    """
    fetch = subprocess.run(
        ["git", "fetch", "--quiet", "--no-tags", MAIN_REPOSITORY, "main"],
        cwd=ROOT, capture_output=True, text=True,
    )
    if fetch.returncode != 0:
        return None
    names = branch_diff("--name-only", "-z")
    return None if names is None else [path for path in names.split("\0") if path]


def branch_diff(*arguments: str) -> str | None:
    """What `git diff` says this branch changes since it left the fetched main."""
    diff = subprocess.run(
        ["git", "diff", "--no-renames", "FETCH_HEAD...HEAD", *arguments],
        cwd=ROOT, capture_output=True, text=True,
    )
    return diff.stdout if diff.returncode == 0 else None


def changes_ui(path: str) -> bool:
    if path.startswith(UI_PATHS):
        return True
    source = ROOT / path
    if not path.startswith("Sources/") or source.suffix != ".swift":
        return False
    if source.is_file() and "import SwiftUI" in source.read_text(encoding="utf-8"):
        return True
    # A source that was deleted or dropped the import still says so in the diff.
    diff = branch_diff("--", path)
    return diff is None or "import SwiftUI" in diff


def ui_tests_needed(mode: str) -> bool:
    """Fast mode runs the UI tests when the branch changes the UI, or might."""
    if mode != "fast":
        return mode == "full"
    changes = branch_changes()
    return changes is None or any(changes_ui(path) for path in changes)


def build_xcode_steps(
    mode: str,
    derived_data: Path,
    ios_dest: str,
    watch_dest: str | None,
    run_ui_tests: bool,
) -> list[tuple[str, list[str]]]:
    """Return ordered xcodebuild steps running at most one simulator at a time."""
    if mode == "contracts":
        return []
    pkgs = derived_data / "SourcePackages"
    ios_dd = derived_data / "ios"
    mac_dd = derived_data / "mac"
    watch_dd = derived_data / "watch"
    ios_unit_extra = [] if run_ui_tests else ["-skip-testing:PomodoroughUITests"]
    ios_app = ios_dd / "Build" / "Products" / "Debug-iphonesimulator" / "Pomodorough.app"
    ios_base = run_fast_tests.xcodebuild_base("Pomodorough-iOS", ios_dest, ios_dd, pkgs)
    steps: list[tuple[str, list[str]]] = [
        ("macos-commands", run_fast_tests.xcodebuild_base("Pomodorough-macOS-Commands", "platform=macOS", mac_dd, pkgs) + ["test"]),
        ("macos-unit", run_fast_tests.xcodebuild_base("Pomodorough-macOS", "platform=macOS", mac_dd, pkgs) + ["test"]),
        ("macos-compat", run_fast_tests.xcodebuild_base("PersistedStateCompatibility-macOS", "platform=macOS", mac_dd, pkgs) + ["test"]),
        ("ios-build", ios_base + ["build-for-testing"]),
        ("verify-ios-core", [sys.executable, str(SCRIPTS_DIR / "verify_shared_core_provenance.py"), "--core", str(SHARED_CORE_DIR), "--product", str(ios_app)]),
        ("ios-tests", ios_base + ios_unit_extra + ["test-without-building"]),
        ("ios-compat", run_fast_tests.xcodebuild_base("PersistedStateCompatibility-iOS", ios_dest, ios_dd, pkgs) + ["test"]),
    ]
    if mode == "full":
        if not watch_dest:
            raise RuntimeError("No available watchOS simulator found for --mode full")
        steps.append(("watchos-tests", run_fast_tests.xcodebuild_base("Pomodorough-watchOS", watch_dest, watch_dd, pkgs) + ["test"]))
    return steps


def run_step_or_fail(name: str, command: list[str], log_dir: Path) -> int:
    step_name, rc, dt, log_path = run_logged_step(name, command, log_dir)
    print(f"{step_name:22s} {'PASS' if rc == 0 else f'FAIL(rc={rc})':12s} {dt:6.1f}s", flush=True)
    if rc != 0:
        print_failure_tail(log_path)
    return rc


def run_logged_step(name: str, command: list[str], log_dir: Path) -> tuple[str, int, float, Path]:
    return run_fast_tests.run_step(name, command, log_dir)


def print_failure_tail(log_path: Path, lines: int = 40) -> None:
    text = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    print(f"--- tail {log_path} ---", file=sys.stderr)
    for line in text[-lines:]:
        print(line, file=sys.stderr)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("contracts", "fast", "full"), default="fast")
    parser.add_argument("--derived-data", type=Path, default=DEFAULT_DERIVED_DATA)
    parser.add_argument("--ios-runtime", default=None, help="Optional iOS runtime prefix (e.g. 27)")
    parser.add_argument("--skip-core-fetch", action="store_true", help="Keep checked-in Resources/SharedCore (offline local runs)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    log_dir = args.derived_data / "logs"
    log_dir.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()

    if not args.skip_core_fetch:
        rc = run_step_or_fail("fetch-shared-core", ["bash", str(SCRIPTS_DIR / "fetch_shared_core.sh")], log_dir)
        if rc != 0:
            return rc

    for name, command in contract_steps():
        rc = run_step_or_fail(name, command, log_dir)
        if rc != 0:
            return rc

    xg_name, xg_rc, xg_dt, xg_out = verify_xcodegen_idempotence()
    print(f"{xg_name:22s} {'PASS' if xg_rc == 0 else f'FAIL(rc={xg_rc})':12s} {xg_dt:6.1f}s", flush=True)
    if xg_rc != 0:
        if xg_out:
            print(xg_out, file=sys.stderr)
        return xg_rc

    if args.mode == "contracts":
        print(f"Total wall time: {time.monotonic() - started:.1f}s", flush=True)
        return 0

    sync_package_cache(args.derived_data)
    ios_dest = run_fast_tests.pick_ios_destinations(1, runtime_prefix=args.ios_runtime)[0]
    watch_dest = run_fast_tests.pick_watch_destination() if args.mode == "full" else None
    run_ui_tests = ui_tests_needed(args.mode)
    print(f"UI tests: {'run' if run_ui_tests else 'skipped, this branch changes no UI'}", flush=True)
    for name, command in build_xcode_steps(args.mode, args.derived_data, ios_dest, watch_dest, run_ui_tests):
        rc = run_step_or_fail(name, command, log_dir)
        if rc != 0:
            return rc

    print(f"Total wall time: {time.monotonic() - started:.1f}s", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
