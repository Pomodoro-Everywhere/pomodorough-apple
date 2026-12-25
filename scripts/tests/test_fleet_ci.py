"""Unit tests for scripts/fleet_ci.py (no native xcodebuild or network calls)."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import fleet_ci


class FleetCITests(unittest.TestCase):
    def test_defaults_use_fast_mode_and_gitignored_derived_data(self) -> None:
        args = fleet_ci.parse_args([])
        self.assertEqual(args.mode, "fast")
        self.assertEqual(args.derived_data, fleet_ci.DEFAULT_DERIVED_DATA)
        self.assertIn(".derivedData", args.derived_data.parts)

    def test_contracts_mode_schedules_no_xcodebuild_steps(self) -> None:
        steps = fleet_ci.build_xcode_steps("contracts", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1")
        self.assertEqual(steps, [])
        names = [name for name, _ in fleet_ci.contract_steps()]
        self.assertEqual(
            names,
            ["check-docs", "script-tests", "interface-contract", "protocol-fixture", "workflow-pins"],
        )

    def test_fast_mode_runs_macos_and_ios_unit_plus_compat_skipping_ui_and_watch(self) -> None:
        steps = fleet_ci.build_xcode_steps("fast", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1")
        names = [name for name, _ in steps]
        self.assertEqual(
            names,
            ["macos-commands", "macos-unit", "macos-compat", "ios-build", "verify-ios-core", "ios-tests", "ios-compat"],
        )
        by_name = dict(steps)
        self.assertIn("build-for-testing", by_name["ios-build"])
        self.assertIn("verify_shared_core_provenance.py", " ".join(by_name["verify-ios-core"]))
        self.assertIn("test-without-building", by_name["ios-tests"])
        self.assertIn("-skip-testing:PomodoroughUITests", by_name["ios-tests"])
        self.assertIn("platform=iOS Simulator,id=IOS1", by_name["ios-tests"])

    def test_full_mode_includes_ui_and_watchos_sequentially(self) -> None:
        steps = fleet_ci.build_xcode_steps("full", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1")
        names = [name for name, _ in steps]
        self.assertEqual(
            names,
            ["macos-commands", "macos-unit", "macos-compat", "ios-build", "verify-ios-core", "ios-tests", "ios-compat", "watchos-tests"],
        )
        ios_cmd = dict(steps)["ios-tests"]
        self.assertNotIn("-skip-testing:PomodoroughUITests", ios_cmd)
        self.assertIn("platform=watchOS Simulator,id=W1", dict(steps)["watchos-tests"])

    def test_full_mode_fails_closed_without_watch_simulator(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "watchOS simulator"):
            fleet_ci.build_xcode_steps("full", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", None)

    def test_xcodegen_check_refuses_dirty_project_without_reverting(self) -> None:
        with (
            patch.object(fleet_ci.shutil, "which", return_value="/opt/homebrew/bin/xcodegen"),
            patch.object(fleet_ci, "project_dirty_details", return_value="M Pomodorough.xcodeproj/project.pbxproj"),
            patch.object(fleet_ci.subprocess, "run") as run_mock,
        ):
            name, rc, _, detail = fleet_ci.verify_xcodegen_idempotence()
        self.assertEqual(name, "xcodegen-check")
        self.assertEqual(rc, 1)
        self.assertIn("Refusing to run xcodegen", detail)
        run_mock.assert_not_called()

    def test_sync_package_cache_invalidates_workspace_state_on_lock_change(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dd = root / "dd"
            pkgs = dd / "SourcePackages"
            pkgs.mkdir(parents=True)
            state = pkgs / "workspace-state.json"
            lock = root / "Package.resolved"
            lock.write_text('{"version":3,"pins":["a"]}', encoding="utf-8")
            state.write_text("{}", encoding="utf-8")

            self.assertTrue(fleet_ci.sync_package_cache(dd, lock))
            self.assertFalse(state.exists())

            state.write_text("{}", encoding="utf-8")
            self.assertFalse(fleet_ci.sync_package_cache(dd, lock))
            self.assertTrue(state.exists())

            lock.write_text('{"version":3,"pins":["b"]}', encoding="utf-8")
            self.assertTrue(fleet_ci.sync_package_cache(dd, lock))
            self.assertFalse(state.exists())


if __name__ == "__main__":
    unittest.main()
