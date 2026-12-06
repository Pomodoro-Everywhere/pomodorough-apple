#!/usr/bin/env python3
"""Parallel unittest runner for scripts/tests grouped by test module."""

from __future__ import annotations

import argparse
import concurrent.futures
import os
from pathlib import Path
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = ROOT / "scripts" / "tests"
ISOLATED_MODULES = frozenset({"test_xcode_test_runner.py"})


def discover_test_files(start_dir: Path = TESTS_DIR, pattern: str = "test_*.py") -> list[Path]:
    """Return sorted unittest files matching pattern."""
    return sorted(path for path in start_dir.glob(pattern) if path.is_file())


def partition_modules(files: list[Path], workers: int) -> list[list[Path]]:
    """Keep heavy signal/launchctl modules isolated and pack the rest."""
    isolated = [[path] for path in files if path.name in ISOLATED_MODULES]
    others = [path for path in files if path.name not in ISOLATED_MODULES]
    if not others:
        return isolated
    remaining = max(1, workers - len(isolated))
    buckets: list[list[Path]] = [[] for _ in range(min(remaining, len(others)))]
    for index, path in enumerate(others):
        buckets[index % len(buckets)].append(path)
    return isolated + [bucket for bucket in buckets if bucket]


def run_module_batch(paths: list[Path]) -> tuple[list[str], int, float, str]:
    """Run a batch of test files sequentially in one clean Python subprocess."""
    started = time.monotonic()
    names = [path.name for path in paths]
    combined: list[str] = []
    for path in paths:
        result = subprocess.run(
            [sys.executable, "-m", "unittest", str(path)],
            cwd=ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            output = (result.stdout + result.stderr).strip()
            return names, result.returncode, time.monotonic() - started, output
        combined.append(result.stderr.strip())
    return names, 0, time.monotonic() - started, "\n".join(combined)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--workers",
        type=int,
        default=2,
        help="Maximum worker processes (default: 2 to avoid signal/CPU contention)",
    )
    parser.add_argument("--pattern", default="test_*.py", help="Test filename glob")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    files = discover_test_files(pattern=args.pattern)
    if not files:
        print("No script test files matched", file=sys.stderr)
        return 1
    batches = partition_modules(files, max(1, args.workers))
    started = time.monotonic()
    failures = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(batches)) as pool:
        for names, rc, dt, output in pool.map(run_module_batch, batches):
            label = ", ".join(names) if len(names) <= 2 else f"{len(names)} modules"
            status = "OK" if rc == 0 else f"FAIL(rc={rc})"
            print(f"  {status:10s} {dt:6.1f}s  {label}", flush=True)
            if rc != 0:
                failures += 1
                print(output, file=sys.stderr, flush=True)
    elapsed = time.monotonic() - started
    print(f"Finished {len(files)} test modules in {elapsed:.1f}s ({len(batches)} workers)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
