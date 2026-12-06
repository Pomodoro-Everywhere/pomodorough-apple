#!/usr/bin/env python3
"""Deterministic, duration-balanced shard planner for PomodoroughUITests."""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys


ROOT = Path(__file__).resolve().parents[1]
UI_TESTS_DIR = ROOT / "UITests"
TARGET = "PomodoroughUITests"
SPLIT_THRESHOLD = 2
DEFAULT_TEST_WEIGHT = 30

# Historical CI runtimes (seconds, release run 47636302488) used only to pack
# shards evenly; newly added classes/tests automatically use DEFAULT_TEST_WEIGHT.
CLASS_WEIGHTS = {
    "PomodoroughArrivalsBreakdownUITests": 487,
    "PomodoroughTimerPrimaryControlUITests": 282,
    "PomodoroughTaskRowSwipeUITests": 210,
    "PomodoroughTaskDeletionUndoUITests": 200,
    "PomodoroughTimerDialAccessibilityUITests": 191,
    "PomodoroughPolishUITests": 179,
    "PomodoroughAU01ComposerFocusUITests": 149,
    "PomodoroughLargeTextOverlapUITests": 128,
    "PomodoroughAddTaskU03ContrastUITests": 105,
    "PomodoroughNetworkFormUITests": 99,
    "PomodoroughTimerAlertsRecoveryUITests": 92,
    "PomodoroughAccountStatusUITests": 87,
    "PomodoroughLandscapeChromeUITests": 80,
    "PomodoroughArrivalsStatusLineUITests": 68,
    "PomodoroughTimerTaskPickerUITests": 55,
    "PomodoroughLargeTextLayoutUITests": 51,
    "PomodoroughInputRulesUITests": 42,
    "PomodoroughLightAccentContrastUITests": 29,
}

METHOD_WEIGHTS = {
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInLandscapeAtTheDefaultTextSize": 216,
    "PomodoroughAccessibilityUITests/testAccessibleReadoutKeepsVividPhaseAccents": 157,
    "PomodoroughAccessibilityUITests/testTaskPickerGlyphsContainUnassignedAndLongTitleAtXXXL": 146,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerTabSelectionShowsResponsiveCard": 144,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCornersAtAccessibilityXXXL": 120,
    "PomodoroughAccessibilityUITests/testTimerControlsFitAboveTabsWithoutScrolling": 116,
    "PomodoroughAccessibilityUITests/testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable": 112,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInLandscapeAtTheLargestStandardTextSize": 97,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCorners": 90,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInLandscapeAtTheLargestTextSize": 82,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInLandscapeAtTheThirdAccessibilityTextSize": 78,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerChromeRestoresNavigationOnPortrait": 77,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInPortraitAtTheLargestTextSize": 66,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInPortraitAtTheLargestStandardTextSize": 64,
    "PomodoroughAccessibilityUITests/testTaskPickerTitleStaysContainedAtAccessibilityXXXL": 64,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInPortraitAtTheThirdAccessibilityTextSize": 61,
}


def discover_test_classes(ui_tests_dir: Path = UI_TESTS_DIR) -> dict[str, list[str]]:
    """Return {ClassName: [testMethod, ...]} across UITests/*.swift."""
    classes: dict[str, list[str]] = {}
    for path in sorted(ui_tests_dir.glob("*.swift")):
        text = path.read_text(encoding="utf-8")
        found = re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", text)
        if not found:
            continue
        if len(found) != 1:
            raise ValueError(f"{path.name} defines multiple XCTestCase classes: {found}")
        methods = re.findall(r"^\s*func\s+(test\w+)\s*\(\s*\)", text, re.MULTILINE)
        if not methods:
            raise ValueError(f"{path.name} defines XCTestCase {found[0]} with no test methods")
        classes[found[0]] = methods
    return classes


def shard_units(classes: dict[str, list[str]]) -> list[tuple[str, int]]:
    """Expand large classes to test-method units; keep smaller classes whole."""
    units: list[tuple[str, int]] = []
    for cls, methods in sorted(classes.items()):
        if len(methods) > SPLIT_THRESHOLD:
            fallback = max(DEFAULT_TEST_WEIGHT, CLASS_WEIGHTS.get(cls, 0) // len(methods))
            for method in methods:
                key = f"{cls}/{method}"
                units.append((f"{TARGET}/{key}", METHOD_WEIGHTS.get(key, fallback)))
        else:
            weight = CLASS_WEIGHTS.get(cls, len(methods) * DEFAULT_TEST_WEIGHT)
            units.append((f"{TARGET}/{cls}", weight))
    return units


def plan_shards(total: int, ui_tests_dir: Path = UI_TESTS_DIR) -> list[list[str]]:
    """Assign every UI test unit to exactly one shard using LPT bin packing."""
    if total < 1:
        raise ValueError("total shards must be >= 1")
    units = shard_units(discover_test_classes(ui_tests_dir))
    ordered = sorted(units, key=lambda item: (-item[1], item[0]))
    buckets: list[list[str]] = [[] for _ in range(total)]
    loads = [0] * total
    for identifier, weight in ordered:
        lightest = min(range(total), key=lambda idx: (loads[idx], idx))
        buckets[lightest].append(identifier)
        loads[lightest] += weight
    return [sorted(bucket) for bucket in buckets]


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--shard", type=int, required=True, help="1-based shard index")
    parser.add_argument("--total", type=int, required=True, help="Total shard count")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not (1 <= args.shard <= args.total):
        raise SystemExit(f"shard {args.shard} out of range 1..{args.total}")
    shards = plan_shards(args.total)
    selected = shards[args.shard - 1]
    if not selected:
        raise SystemExit(f"shard {args.shard}/{args.total} is empty")
    for identifier in selected:
        print(f"-only-testing:{identifier}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
