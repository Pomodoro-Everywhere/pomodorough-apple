"""Unit tests for scripts/fleet_ci.py (no native xcodebuild or network calls)."""

from __future__ import annotations

from pathlib import Path
import subprocess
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
        steps = fleet_ci.build_xcode_steps("contracts", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1", False)
        self.assertEqual(steps, [])
        names = [name for name, _ in fleet_ci.contract_steps()]
        self.assertEqual(
            names,
            ["check-docs", "script-tests", "interface-contract", "protocol-fixture", "workflow-pins"],
        )

    def test_fast_mode_without_ui_changes_skips_ui_and_watch(self) -> None:
        steps = fleet_ci.build_xcode_steps("fast", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1", False)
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

    def test_fast_mode_runs_ui_tests_for_a_branch_that_changes_the_ui(self) -> None:
        steps = fleet_ci.build_xcode_steps("fast", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", None, True)
        self.assertNotIn("-skip-testing:PomodoroughUITests", dict(steps)["ios-tests"])

    def test_ui_tests_follow_the_files_a_branch_changes(self) -> None:
        cases = [
            (["Sources/Views/TodayScreen.swift"], True),
            (["Sources/Views/DeletedScreen.swift"], True),
            (["UITests/ResetTestApplication.swift"], True),
            (["Resources/Localizable.xcstrings"], True),
            (["README.md", "Sources/PomodoroughTheme.swift"], True),
            (["Sources/APIClient.swift", "Tests/TodayScreenTests.swift", "README.md"], False),
            ([], False),
            (None, True),
        ]
        for changes, needed in cases:
            with self.subTest(changes=changes), patch.object(fleet_ci, "branch_changes", return_value=changes), \
                    patch.object(fleet_ci, "branch_diff", return_value=""):
                self.assertEqual(fleet_ci.ui_tests_needed("fast"), needed)

    def test_ui_tests_follow_sources_that_were_interface_before_the_branch(self) -> None:
        interface, plain = "import SwiftUI\nlet wide = true\n", "import Foundation\nlet wide = true\n"
        cases = [
            ("deleted interface", interface, None, True),
            ("dropped the import", interface, "import CoreGraphics\nlet wide = false\n", True),
            ("deleted other source", plain, None, False),
            ("changed other source", plain, "import Foundation\nlet wide = false\n", False),
        ]
        for name, before, after, needed in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as tmp:
                main, checkout = Path(tmp) / "main", Path(tmp) / "checkout"
                self.git(tmp, "init", "-q", "-b", "main", str(main))
                self.commit(main, "Sources/Layout.swift", before)
                self.git(tmp, "clone", "-q", str(main), str(checkout))
                self.commit(checkout, "Sources/Layout.swift", after)
                with patch.object(fleet_ci, "ROOT", checkout), \
                        patch.object(fleet_ci, "MAIN_REPOSITORY", str(main)):
                    self.assertEqual(fleet_ci.ui_tests_needed("fast"), needed)

    def test_full_mode_always_runs_ui_tests_and_contracts_never_does(self) -> None:
        with patch.object(fleet_ci, "branch_changes") as branch_changes:
            self.assertTrue(fleet_ci.ui_tests_needed("full"))
            self.assertFalse(fleet_ci.ui_tests_needed("contracts"))
        branch_changes.assert_not_called()

    def test_branch_changes_lists_only_the_branch_and_is_unknown_without_main(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, checkout = Path(tmp) / "main", Path(tmp) / "checkout"
            self.git(tmp, "init", "-q", "-b", "main", str(main))
            self.commit(main, "shared.txt")
            self.git(tmp, "clone", "-q", str(main), str(checkout))
            self.commit(main, "only on main.txt")
            self.commit(checkout, "only on branch.txt")
            with patch.object(fleet_ci, "ROOT", checkout), patch.object(fleet_ci, "MAIN_REPOSITORY", str(main)):
                self.assertEqual(fleet_ci.branch_changes(), ["only on branch.txt"])
            with patch.object(fleet_ci, "ROOT", checkout), patch.object(fleet_ci, "MAIN_REPOSITORY", tmp + "/gone"):
                self.assertIsNone(fleet_ci.branch_changes())

    def git(self, directory: Path | str, *arguments: str) -> None:
        settings = ["user.name=Test", "user.email=test@example.invalid", "core.hooksPath=/dev/null", "commit.gpgSign=false"]
        options = [option for setting in settings for option in ("-c", setting)]
        subprocess.run(["git", *options, *arguments], cwd=directory, check=True, capture_output=True)

    def commit(self, repository: Path, name: str, content: str | None = "content") -> None:
        """Commits the file with this content, or its deletion for None."""
        file = repository / name
        if content is None:
            file.unlink()
        else:
            file.parent.mkdir(exist_ok=True)
            file.write_text(content, encoding="utf-8")
        self.git(repository, "add", "--all")
        self.git(repository, "commit", "-q", "-m", name)

    def test_full_mode_includes_ui_and_watchos_sequentially(self) -> None:
        steps = fleet_ci.build_xcode_steps("full", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", "platform=watchOS Simulator,id=W1", True)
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
            fleet_ci.build_xcode_steps("full", Path("/tmp/dd"), "platform=iOS Simulator,id=IOS1", None, True)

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
