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

# Measured runtimes (seconds) used only to pack shards evenly; newly added
# classes/tests automatically use DEFAULT_TEST_WEIGHT.
CLASS_WEIGHTS = {
    "PomodoroughTaskRowSwipeUITests": 24,
    "PomodoroughAU01ComposerFocusUITests": 27,
    "PomodoroughTaskDeletionUndoUITests": 29,
    "PomodoroughTimerAlertsRecoveryUITests": 43,
    "PomodoroughLandscapeChromeUITests": 24,
    "PomodoroughInputRulesUITests": 6,
    "PomodoroughNetworkFormUITests": 6,
    "PomodoroughAccountFailureUITests": 6,
    "PomodoroughHistoryRefreshUITests": 2,
}

METHOD_WEIGHTS = {
    "PomodoroughAccessibilityUITests/testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable": 47,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCornersAtAccessibilityXXXL": 34,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerTabSelectionShowsResponsiveCard": 34,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheThirdAccessibilityTextSize": 30,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerChromeRestoresNavigationOnPortrait": 28,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheLargestTextSize": 21,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCorners": 21,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheLargestStandardTextSize": 18,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheDefaultTextSize": 18,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapBelowItsTextAtAccessibilityXXXL": 15,
    "PomodoroughTaskDeletionUndoUITests/testUndoBannerOutlastsFormerTimeoutAndCommitsOnBoundaries": 13,
    "PomodoroughTaskDeletionUndoUITests/testKillDuringUndoWindowCommitsPendingAndKeepsUndoneTask": 12,
    "PomodoroughRoomJoinSafetyUITests/testValidateAndJoinStaysAboveTheKeyboardWithALongInvite": 11,
    "PomodoroughAccessibilityUITests/testTimerControlsFitAboveTabsWithoutScrolling": 10,
    "PomodoroughTaskRowSwipeUITests/testVerticalDragStartingOnTaskRowScrollsBoardAtAccessibilityXXXL": 10,
    "PomodoroughRoomJoinSafetyUITests/testFailedJoinKeepsSheetAndLeavesWorkspaceUnchanged": 9,
    "PomodoroughAccessibilityUITests/testForcedRTLTestConfigurationMirrorsAndKeepsEnglishRoutesReachable": 8,
    "PomodoroughRoomJoinSafetyUITests/testTypedLineStaysAboveTheDockAtTheLargestTextSize": 8,
    "PomodoroughTaskRowSwipeUITests/testRightToLeftSwipeFollowsTheFingerAndRevealsDelete": 8,
    "PomodoroughRoomJoinSafetyUITests/testValidateAndJoinAnswersTapsAcrossAllBarEdges": 7,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldStaysAboveTheDockWhileTypingAndAfterAFailedJoin": 7,
    "PomodoroughTaskRowSwipeUITests/testPartialAndFullSwipeDeleteActionsAndUndo": 6,
    "PomodoroughAccessibilityUITests/testEveryPrimaryRouteExposesAccountAndNetworkHierarchy": 6,
    "PomodoroughAccessibilityUITests/testPhaseRowFrameAndTapsAcrossEdges": 6,
    "PomodoroughAccessibilityUITests/testSecondaryButtonsRenderSkipFinishCancel": 5,
    "PomodoroughAccessibilityUITests/testTimerProductionDivisionsAvoidCountdownAndActions": 5,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheTrailingEdgeOfItsBar": 5,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheLeadingEdgeOfItsBar": 5,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheTopEdgeOfItsBar": 5,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapBelowItsText": 5,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapAboveItsText": 4,
    "PomodoroughRoomJoinSafetyUITests/testSheetOpensAtTheHeadingAtTheFirstAccessibilityTextSize": 4,
    "PomodoroughRoomJoinSafetyUITests/testSheetOpensAtTheHeadingAtTheLargestTextSize": 4,
    "PomodoroughTaskDeletionUndoUITests/testUndoBannerActionsStayReachableAtAccessibilityXXXL": 4,
    "PomodoroughTimerAlertsRecoveryUITests/testSkippingOnboardingStillExposesTimerAlertsRecoveryInAccount": 2,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheBottomEdgeOfItsBar": 2,
    "PomodoroughAccessibilityUITests/testVoiceOverUsesOneElementPerTimerTaskAndPhaseControl": 2,
    # Duo-only tests skip immediately on non-Duo iPhones.
    "PomodoroughAccessibilityUITests/testDuoClosedToUnfoldedKeepsNavigationReachable": 1,
    "PomodoroughAccessibilityUITests/testDuoBookSelectedTitleAvoidsStartAtXXXL": 1,
    "PomodoroughAccessibilityUITests/testDuoBookTimerControlsReachableAtLarge": 1,
    "PomodoroughAccessibilityUITests/testDuoBookTimerControlsReachableAtAccessibilityXXL": 1,
    "PomodoroughAccessibilityUITests/testDuoBookTimerControlsReachableAtAccessibilityXXXL": 1,
    "PomodoroughAccessibilityUITests/testDuoBookIdleControlsReachableBelowConflictBannerAtAccessibilityXXL": 1,
    "PomodoroughAccessibilityUITests/testDuoBookIdleControlsReachableBelowConflictBannerAtAccessibilityXXXL": 1,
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


def plan_shards(
    total: int,
    ui_tests_dir: Path = UI_TESTS_DIR,
    initial_loads: list[int] | None = None,
) -> list[list[str]]:
    """Assign every UI test unit to exactly one shard using LPT bin packing."""
    if total < 1:
        raise ValueError("total shards must be >= 1")
    units = shard_units(discover_test_classes(ui_tests_dir))
    ordered = sorted(units, key=lambda item: (-item[1], item[0]))
    buckets: list[list[str]] = [[] for _ in range(total)]
    loads = list(initial_loads) if initial_loads is not None else [0] * total
    if len(loads) != total:
        raise ValueError(f"initial_loads length {len(loads)} != total {total}")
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
