#!/usr/bin/env python3
"""Parallel unittest runner for scripts/tests with method sharding for heavy suites."""

from __future__ import annotations

import argparse
import ast
import concurrent.futures
import os
from pathlib import Path
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[1]
TESTS_DIR = ROOT / "scripts" / "tests"
SHARDED_MODULES = frozenset({"test_xcode_test_runner.py"})
MAX_HEAVY_MODULE_SHARDS = 2


def discover_test_files(start_dir: Path = TESTS_DIR, pattern: str = "test_*.py") -> list[Path]:
    """Return sorted unittest files matching pattern."""
    return sorted(path for path in start_dir.glob(pattern) if path.is_file())


def discover_test_ids(path: Path) -> list[str]:
    """Return dotted unittest test method IDs declared in a test module."""
    module = ".".join(path.relative_to(ROOT).with_suffix("").parts)
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    test_ids: list[str] = []
    for node in tree.body:
        if not isinstance(node, ast.ClassDef):
            continue
        if not any(ast.unparse(base).endswith("TestCase") for base in node.bases):
            continue
        for item in node.body:
            if isinstance(item, ast.FunctionDef) and item.name.startswith("test_"):
                test_ids.append(f"{module}.{node.name}.{item.name}")
    return test_ids


def shard_module(path: Path, shards: int) -> list[tuple[str, list[str]]]:
    """Split a heavy test module round-robin across unittest target shards."""
    test_ids = discover_test_ids(path)
    if shards <= 1 or len(test_ids) < shards:
        return [(path.name, [str(path)])]
    buckets: list[list[str]] = [[] for _ in range(shards)]
    for index, test_id in enumerate(test_ids):
        buckets[index % shards].append(test_id)
    return [
        (f"{path.name} [{index + 1}/{shards}]", bucket)
        for index, bucket in enumerate(buckets)
        if bucket
    ]


def build_jobs(files: list[Path], workers: int) -> list[tuple[str, list[str]]]:
    """Build (label, unittest-targets) work items balanced across workers."""
    jobs: list[tuple[str, list[str]]] = []
    others: list[Path] = []
    for path in files:
        if path.name in SHARDED_MODULES:
            jobs.extend(shard_module(path, min(MAX_HEAVY_MODULE_SHARDS, max(1, workers))))
        else:
            others.append(path)
    if not others:
        return jobs
    bucket_count = min(max(1, workers), len(others))
    buckets: list[list[str]] = [[] for _ in range(bucket_count)]
    for index, path in enumerate(others):
        buckets[index % bucket_count].append(str(path))
    for index, bucket in enumerate(buckets):
        label = (
            Path(bucket[0]).name
            if len(bucket) == 1
            else f"{len(bucket)} modules [{index + 1}/{bucket_count}]"
        )
        jobs.append((label, bucket))
    return jobs


def run_job(job: tuple[str, list[str]]) -> tuple[str, int, float, str]:
    """Run one unittest target list in a clean Python subprocess."""
    label, targets = job
    started = time.monotonic()
    result = subprocess.run(
        [sys.executable, "-m", "unittest", *targets],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    output = (result.stdout + result.stderr).strip()
    return label, result.returncode, time.monotonic() - started, output


def default_workers() -> int:
    """Cap worker processes at 3 to avoid launchctl and signal contention."""
    cpus = os.cpu_count() or 2
    return max(2, min(3, cpus))


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--workers",
        type=int,
        default=default_workers(),
        help="Maximum worker processes (default: min(4, cpu_count))",
    )
    parser.add_argument("--pattern", default="test_*.py", help="Test filename glob")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    files = discover_test_files(pattern=args.pattern)
    if not files:
        print("No script test files matched", file=sys.stderr)
        return 1
    workers = max(1, args.workers)
    jobs = build_jobs(files, workers)
    started = time.monotonic()
    failures = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for label, rc, dt, output in pool.map(run_job, jobs):
            status = "OK" if rc == 0 else f"FAIL(rc={rc})"
            print(f"  {status:10s} {dt:6.1f}s  {label}", flush=True)
            if rc != 0:
                failures += 1
                print(output, file=sys.stderr, flush=True)
    elapsed = time.monotonic() - started
    print(f"Finished {len(files)} test modules in {elapsed:.1f}s ({workers} workers)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
