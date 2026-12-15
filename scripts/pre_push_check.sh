#!/usr/bin/env bash
# Fast local pre-push verification gate for Pomodorough Apple.
# Runs static contracts first (fail-fast), script tests when scripts/workflows
# changed, and incremental macOS + iOS unit tests on local Apple Silicon.
set -euo pipefail

# Git exports repo env vars into hooks; clear them so nested test fixtures
# running `git init` never inherit our repository's GIT_DIR.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DERIVED_DATA_PATH="${POMODOROUGH_PRE_PUSH_DERIVED_DATA:-$HOME/Library/Caches/PomodoroughPrePushDerivedData}"
RUN_FULL="${POMODOROUGH_PRE_PUSH_FULL:-0}"
START_EPOCH="$(date +%s)"

log_phase() {
  local now
  now="$(date +%s)"
  printf '\n[%3ds] ==> %s\n' "$((now - START_EPOCH))" "$1"
}

changed_files() {
  local upstream
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
  if [[ -n "$upstream" ]]; then
    git diff --name-only "$upstream"...HEAD 2>/dev/null || true
  else
    git diff --name-only HEAD~1..HEAD 2>/dev/null || true
  fi
}

pick_ios_simulator_udid() {
  xcrun simctl list devices available --json | python3 -c '
import json, sys
devices = json.load(sys.stdin).get("devices", {})
booted, fallback = [], []
for runtime, items in sorted(devices.items(), reverse=True):
    if "iOS-" not in runtime:
        continue
    for dev in items:
        if not dev.get("isAvailable", True) or "iPhone" not in dev.get("name", ""):
            continue
        if dev.get("state") == "Booted":
            booted.append(dev["udid"])
        else:
            fallback.append(dev["udid"])
print(booted[0] if booted else (fallback[0] if fallback else ""))
'
}

log_phase "Contract checks (docs, interface, protocol, workflow pins)"
python3 scripts/check_docs.py
python3 scripts/check_interface_contract.py
python3 scripts/check_protocol_fixture.py
python3 scripts/check_workflow_pins.py

CHANGED="$(changed_files)"
if [[ "$RUN_FULL" == "1" ]] || printf '%s\n' "$CHANGED" | grep -Eq '^(scripts/|\.github/workflows/|project\.yml)'; then
  log_phase "Script and workflow unit tests"
  python3 scripts/run_script_tests.py
fi

if [[ "$RUN_FULL" == "1" ]] || [[ -z "$CHANGED" ]] || printf '%s\n' "$CHANGED" | grep -Eq '^(Sources/|Shared/|Tests/|MacCommandTests/|LiveActivity/|Watch/|Resources/|Supporting/|Pomodorough\.xcodeproj/|project\.yml)'; then
  log_phase "macOS unit and command tests (incremental)"
  xcodebuild \
    -project Pomodorough.xcodeproj \
    -scheme Pomodorough-macOS \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -xcconfig Supporting/OptimizedTests.xcconfig \
    CODE_SIGNING_ALLOWED=NO \
    SWIFT_SUPPRESS_WARNINGS=NO \
    test -quiet
  xcodebuild \
    -project Pomodorough.xcodeproj \
    -scheme Pomodorough-macOS-Commands \
    -destination "platform=macOS" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -xcconfig Supporting/OptimizedTests.xcconfig \
    CODE_SIGNING_ALLOWED=NO \
    SWIFT_SUPPRESS_WARNINGS=NO \
    test -quiet

  if [[ "${POMODOROUGH_PRE_PUSH_SKIP_IOS:-0}" != "1" ]]; then
    SIM_UDID="$(pick_ios_simulator_udid)"
    if [[ -n "$SIM_UDID" ]]; then
      log_phase "iOS Simulator unit tests ($SIM_UDID, incremental)"
      xcodebuild \
        -project Pomodorough.xcodeproj \
        -scheme Pomodorough-iOS \
        -destination "platform=iOS Simulator,id=$SIM_UDID" \
        -derivedDataPath "$DERIVED_DATA_PATH" \
        -xcconfig Supporting/OptimizedTests.xcconfig \
        -only-testing:PomodoroughTests \
        SWIFT_SUPPRESS_WARNINGS=NO \
        test -quiet
    else
      echo "pre-push: no available iPhone simulator found; skipping iOS unit tests" >&2
    fi
  fi
fi

log_phase "Local pre-push checks passed"
