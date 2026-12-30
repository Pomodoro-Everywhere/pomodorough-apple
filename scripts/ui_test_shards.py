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
SPLIT_THRESHOLD = 1
DEFAULT_TEST_WEIGHT = 20

# Measured CI runtimes (seconds, CI runs 49265994017 & 50597248078 on iPhone 17 / macos-26)
# used only to pack shards evenly; newly added classes/tests automatically use
# DEFAULT_TEST_WEIGHT.
CLASS_WEIGHTS = {
    "PomodoroughInputRulesUITests": 22,
    "PomodoroughNetworkFormUITests": 36,
    "PomodoroughAccountFailureUITests": 28,
    "PomodoroughAccountSwitchUITests": 40,
    "PomodoroughHistoryRefreshUITests": 20,
}

METHOD_WEIGHTS = {
    "PomodoroughLandscapeChromeUITests/testLandscapeTimerControlsStayApartAndInsideWindowAtXXXL": 142,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerTabSelectionShowsResponsiveCard": 106,
    "PomodoroughLandscapeChromeUITests/testTappingRunningLandscapeCountdownRevealsTabsWithoutPausing": 105,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheThirdAccessibilityTextSize": 83,
    "PomodoroughRoomJoinSafetyUITests/testSheetOpensAtTheHeadingAtTheFirstAccessibilityTextSize": 78,
    "PomodoroughAccessibilityUITests/testPhoneLandscapeTimerChromeRestoresNavigationOnPortrait": 77,
    "PomodoroughAccessibilityUITests/testVoiceOverUsesOneElementPerTimerTaskAndPhaseControl": 72,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCornersAtAccessibilityXXXL": 64,
    "PomodoroughAccessibilityUITests/testCreatingFocusTaskReturnsToIdleTimer": 55,
    "PomodoroughAccessibilityUITests/testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable": 54,
    "PomodoroughAU01ComposerFocusUITests/testAU01FocusSubmitAndUnfocusPreserveFullTitle": 54,
    "PomodoroughAU01ComposerFocusUITests/testAU03AddCollectsHeldInputBeforeStoringTitle": 53,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheLargestTextSize": 53,
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCorners": 51,
    "PomodoroughAccessibilityUITests/testForcedRTLTestConfigurationMirrorsAndKeepsEnglishRoutesReachable": 42,
    "PomodoroughRoomJoinSafetyUITests/testValidateAndJoinStaysAboveTheKeyboardWithALongInvite": 41,
    "PomodoroughAccessibilityUITests/testTimerProductionDivisionsAvoidCountdownAndActions": 38,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheLargestStandardTextSize": 37,
    "PomodoroughTaskDeletionUndoUITests/testUndoBannerOutlastsFormerTimeoutAndCommitsOnBoundaries": 36,
    "PomodoroughAccessibilityUITests/testSecondaryButtonsRenderSkipFinishCancel": 32,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheDefaultTextSize": 31,
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldStaysAboveTheDockWhileTypingAndAfterAFailedJoin": 28,
    "PomodoroughLandscapeChromeUITests/testLandscapeTimerControlsStayApartAndShowTabsRestoresChrome": 25,
    "PomodoroughAccessibilityUITests/testMiniTimerFollowsActiveFocusAcrossTabs": 25,
    "PomodoroughTaskRowSwipeUITests/testRightToLeftSwipeFollowsTheFingerAndRevealsDelete": 24,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapBelowItsTextAtAccessibilityXXXL": 22,
    "PomodoroughRoomJoinSafetyUITests/testFailedJoinKeepsSheetAndLeavesWorkspaceUnchanged": 21,
    "PomodoroughAccessibilityUITests/testTimerControlsFitAboveTabsWithoutScrolling": 21,
    "PomodoroughTaskRowSwipeUITests/testVerticalDragStartingOnTaskRowScrollsBoardAtAccessibilityXXXL": 20,
    "PomodoroughRoomJoinSafetyUITests/testSheetOpensAtTheHeadingAtTheLargestTextSize": 19,
    "PomodoroughRoomJoinSafetyUITests/testTypedLineStaysAboveTheDockAtTheLargestTextSize": 19,
    "PomodoroughTaskDeletionUndoUITests/testKillDuringUndoWindowCommitsPendingAndKeepsUndoneTask": 18,
    "PomodoroughAccessibilityUITests/testEveryPrimaryRouteExposesAccountAndNetworkHierarchy": 17,
    "PomodoroughRoomJoinSafetyUITests/testValidateAndJoinAnswersTapsAcrossAllBarEdges": 16,
    "PomodoroughAccessibilityUITests/testPhaseRowFrameAndTapsAcrossEdges": 14,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheTopEdgeOfItsBar": 13,
    "PomodoroughTimerAlertsRecoveryUITests/testSkippingOnboardingStillExposesTimerAlertsRecoveryInAccount": 13,
    "PomodoroughTaskRowSwipeUITests/testPartialAndFullSwipeDeleteActionsAndUndo": 13,
    "PomodoroughTaskDeletionUndoUITests/testUndoBannerActionsStayReachableAtAccessibilityXXXL": 12,
    "PomodoroughTaskRowSwipeUITests/testBoardFocusMovesBetweenTasksAndUpdatesTimer": 11,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheTrailingEdgeOfItsBar": 10,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapAboveItsText": 7,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheBottomEdgeOfItsBar": 6,
    "PomodoroughTimerAlertsRecoveryUITests/testAllowTimerAlertsAnswersATapNearTheLeadingEdgeOfItsBar": 3,
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapBelowItsText": 2,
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


COLD_SWITCH_WEIGHT = 12

# Tests launched at AccessibilityXXXL; co-locating them avoids repeated ~10s
# cold-launch switches between L and AccessibilityXXXL across shards.
AXXXL_METHODS = frozenset({
    "PomodoroughAccessibilityUITests/testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable",
    "PomodoroughAccessibilityUITests/testTaskDeleteTargetEdgesAndCornersAtAccessibilityXXXL",
    "PomodoroughRoomJoinSafetyUITests/testInviteFieldFitsInBothOrientationsAtTheLargestTextSize",
    "PomodoroughRoomJoinSafetyUITests/testSheetOpensAtTheHeadingAtTheLargestTextSize",
    "PomodoroughRoomJoinSafetyUITests/testTypedLineStaysAboveTheDockAtTheLargestTextSize",
    "PomodoroughTaskDeletionUndoUITests/testUndoBannerActionsStayReachableAtAccessibilityXXXL",
    "PomodoroughTaskRowSwipeUITests/testVerticalDragStartingOnTaskRowScrollsBoardAtAccessibilityXXXL",
    "PomodoroughTimerAlertsRecoveryUITests/testNotNowAnswersATapBelowItsTextAtAccessibilityXXXL",
})


# Tests that always invalidate sharedResetApp or terminate the app, forcing
# a cold launch both for themselves and for the immediately following test.
COLD_RESET_METHODS = frozenset({
    "PomodoroughAccessibilityUITests/testTimerProductionDivisionsAvoidCountdownAndActions",
    "PomodoroughAccessibilityUITests/testVoiceOverUsesOneElementPerTimerTaskAndPhaseControl",
    "PomodoroughLandscapeChromeUITests/testLandscapeTimerControlsStayApartAndInsideWindowAtXXXL",
    "PomodoroughLandscapeChromeUITests/testLandscapeTimerControlsStayApartAndShowTabsRestoresChrome",
    "PomodoroughLandscapeChromeUITests/testTappingRunningLandscapeCountdownRevealsTabsWithoutPausing",
    "PomodoroughTaskDeletionUndoUITests/testKillDuringUndoWindowCommitsPendingAndKeepsUndoneTask",
    "PomodoroughTimerAlertsRecoveryUITests/testSkippingOnboardingStillExposesTimerAlertsRecoveryInAccount",
})


def launch_group(identifier: str) -> str:
    """Return the process launch profile key so matching tests cluster in one shard."""
    key = identifier.split("/", 1)[1] if "/" in identifier else identifier
    if "Duo" in key:
        return "skip"
    if key in AXXXL_METHODS:
        return "ax5"
    if key in COLD_RESET_METHODS:
        return "cold"
    if "LargestStandard" in key or "AtXXXL" in key:
        return "xxxl"
    if "ThirdAccessibility" in key:
        return "ax3"
    if "FirstAccessibility" in key:
        return "ax1"
    if "RTL" in key or "RightToLeft" in key:
        return "rtl"
    return "l"


def _bucket_cost(bucket: list[str], weights: dict[str, int], base_load: int) -> int:
    """Compute true shard duration including alphabetical cold-launch switches."""
    total = base_load
    previous: str | None = None
    for item in sorted(bucket):
        total += weights[item]
        group = launch_group(item)
        if group == "skip":
            continue
        if previous is not None and (group != previous or group in ("rtl", "cold")):
            total += COLD_SWITCH_WEIGHT
        previous = group
    return total


def _bucket_groups(bucket: list[str]) -> set[str]:
    return {launch_group(item) for item in bucket if launch_group(item) != "skip"}


def plan_shards(
    total: int,
    ui_tests_dir: Path = UI_TESTS_DIR,
    initial_loads: list[int] | None = None,
) -> list[list[str]]:
    """Assign every UI test unit to one shard minimizing alphabetical switches."""
    if total < 1:
        raise ValueError("total shards must be >= 1")
    units = shard_units(discover_test_classes(ui_tests_dir))
    base_loads = list(initial_loads) if initial_loads is not None else [0] * total
    if len(base_loads) != total:
        raise ValueError(f"initial_loads length {len(base_loads)} != total {total}")
    weights = dict(units)
    cap = ((sum(base_loads) + sum(weights.values())) / total) * 1.05
    priority = {"ax5": 0, "l": 1, "xxxl": 2, "ax3": 2, "ax1": 2, "rtl": 2, "cold": 2, "skip": 3}
    ordered = sorted(units, key=lambda item: (priority[launch_group(item[0])], -item[1], item[0]))
    buckets: list[list[str]] = [[] for _ in range(total)]
    for remaining_index, (identifier, _) in enumerate(ordered):
        remaining = len(ordered) - remaining_index
        empty = [idx for idx in range(total) if not buckets[idx]]
        group = launch_group(identifier)
        if empty and len(empty) >= remaining:
            choice = min(empty, key=lambda idx: (base_loads[idx], idx))
        else:
            same_only = [
                idx for idx in range(total)
                if group not in ("l", "skip")
                and _bucket_groups(buckets[idx]) == {group}
                and _bucket_cost(buckets[idx] + [identifier], weights, base_loads[idx]) <= cap
            ]
            candidates = same_only if same_only else list(range(total))
            choice = min(
                candidates,
                key=lambda idx: (_bucket_cost(buckets[idx] + [identifier], weights, base_loads[idx]), idx),
            )
        buckets[choice].append(identifier)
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
