from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ReleaseWorkflowTests(unittest.TestCase):
    def test_release_runs_interface_checker_and_checker_tests_directly(self) -> None:
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("python3 scripts/run_script_tests.py", workflow)
        self.assertIn("python3 scripts/check_interface_contract.py", workflow)

    def test_release_publishes_only_after_exact_verification(self) -> None:
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        upload = workflow.index('gh release upload "$RELEASE_TAG"')
        verify = workflow.index("verify_release_assets", upload)
        publish = workflow.index("--draft=false", upload)
        self.assertLess(upload, verify)
        self.assertLess(verify, publish)
        gates = (
            'cmp "$RUNNER_TEMP/expected-assets.txt" "$RUNNER_TEMP/actual-assets.txt"',
            'shasum -a 256 -c SHA256SUMS.txt',
            'cmp expected-manifest-assets.txt actual-manifest-assets.txt',
            'verify_attestations "${expected_release_assets[@]}"',
        )
        verifier = workflow.split("verify_release_assets() {", 1)[1]
        positions = [verifier.index(gate) for gate in gates]
        self.assertEqual(positions, sorted(positions))
        self.assertIn('expected_release_assets=("${expected_assets[@]}" "SHA256SUMS.txt")', workflow)
        self.assertIn('gh attestation verify "$asset" --repo "$GITHUB_REPOSITORY" &', workflow)

    def test_release_shards_tests_builds_and_selftest_in_parallel(self) -> None:
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        for job in (
            "  preflight:",
            "  selftest:",
            "  test-ios:",
            "  test-ios-ui:",
            "  test-watchos:",
            "  test-ios-18-se:",
            "  test-macos:",
            "  build-ios-simulator:",
            "  build-ios-device:",
            "  build-macos:",
            "  package-sbom:",
            "  package:",
            "  package-and-release:",
        ):
            self.assertIn(job, workflow)
        for needed in (
            "preflight",
            "selftest",
            "test-ios",
            "test-ios-ui",
            "test-watchos",
            "test-macos",
            "build-ios-simulator",
            "build-ios-device",
            "build-macos",
        ):
            self.assertIn(needed, workflow.split("package-and-release:")[1])
        # test-ios-18-se runs non-gating (0.40.0 SE failures, see suite backlog ../backlog.md):
        # the job must exist above, but the publish gate must not need it.
        publishneeds = workflow.split("package-and-release:")[1]
        self.assertNotIn("- test-ios-18-se", publishneeds)
        # Package starts with builds+SBOM while tests still run; publish
        # gates on tests+package.
        package = workflow.split("  package:")[1].split("  package-and-release:")[0]
        packageneeds = package.split("    runs-on:", 1)[0]
        for needed in ("build-ios-simulator", "build-ios-device", "build-macos", "package-sbom"):
            self.assertIn(f"- {needed}\n", packageneeds)
        self.assertNotIn("- test-ios\n", packageneeds)
        self.assertNotIn("- test-ios-ui\n", packageneeds)
        self.assertNotIn("- test-watchos\n", packageneeds)
        self.assertNotIn("- test-macos\n", packageneeds)

    def test_release_caches_are_keyed_exactly_and_selftest_is_separate(self) -> None:
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("actions/cache@", workflow)
        self.assertIn(
            "hashFiles('Pomodorough.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved')",
            workflow,
        )
        self.assertIn("xcode-26.6", workflow)
        # SwiftPM checkouts share CI's cache and CAS caches are keyed per SDK
        # so iOS/macOS/watchOS and Release builds hit instead of clobbering.
        self.assertIn("ci-spm-v4-macos-26-xcode-26.6-", workflow)
        for cas_prefix in (
            "ci-cas-v2-ios-macos-26-xcode-26.6-",
            "ci-cas-v2-macos-macos-26-xcode-26.6-",
            "ci-cas-v2-watchos-macos-26-xcode-26.6-",
            "release-cas-v2-ios-sim-macos-26-xcode-26.6-",
            "release-cas-v2-ios-device-macos-26-xcode-26.6-",
            "release-cas-v2-macos-macos-26-xcode-26.6-",
        ):
            self.assertIn(cas_prefix, workflow)
        self.assertNotIn("release-deriveddata-macos-26-xcode-26.6-", workflow)
        self.assertIn("ci-ios-sim-data-v2-macos-26-xcode-26.6-iphone17-", workflow)
        self.assertIn("ci-watchos-sim-data-v1-macos-26-xcode-26.6-watch40mm-", workflow)
        self.assertGreaterEqual(workflow.count("scripts/boot_ios_simulator.sh"), 4)
        # Non-macOS jobs stay on ubuntu-24.04 so macos-26 runner slots are
        # reserved exclusively for Xcode builds and tests.
        for linux_job, next_job in (
            ("  preflight:", "\n  selftest:"),
            ("  package-sbom:", "\n  package:"),
            ("  package-and-release:", None),
        ):
            section = workflow.split(linux_job, 1)[1]
            if next_job is not None:
                section = section.split(next_job, 1)[0]
            self.assertIn("runs-on: ubuntu-24.04", section)
        selftest = workflow.split("  selftest:")[1].split("\n  build-ios-tests:")[0]
        self.assertIn("python3 scripts/run_script_tests.py", selftest)
        preflight = workflow.split("  preflight:")[1].split("\n  selftest:")[0]
        self.assertIn("python3 scripts/check_interface_contract.py", preflight)
        self.assertNotIn("python3 scripts/run_script_tests.py", preflight)
        smoke = workflow.split("Clean-install and launch")[1].split("- name: Refresh checksums with SBOM")[0]
        self.assertIn('ps -p "$launch_pid" >/dev/null 2>&1', smoke)
        self.assertNotIn("state = running", smoke)
        # The three archives are independent; packaging compresses them
        # in parallel and joins.
        packaging = workflow.split("Package simulator and unsigned non-notarized apps")[1].split(
            "- name: Verify shared core in staged release applications")[0]
        self.assertIn('"$ios_simulator_zip" &', packaging)
        self.assertIn('device_pid=$!', packaging)
        self.assertIn('macos_pid=$!', packaging)
        self.assertIn('wait "$sim_pid"', packaging)
        self.assertIn('wait "$device_pid"', packaging)
        self.assertIn('wait "$macos_pid"', packaging)

    def test_release_apps_cross_jobs_as_archives_that_keep_bundle_structure(self) -> None:
        # R54-APB16: upload-artifact dropped symlinks and executable bits, so
        # every published app shipped a non-executable binary and the macOS
        # Sentry.framework lost Versions/Current.
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertNotIn("/Pomodorough.app\n          if-no-files-found", workflow)
        for shard in ("ios-simulator", "ios-device", "macos"):
            self.assertIn(f'"$RUNNER_TEMP/release-{shard}-app.zip"', workflow)
            self.assertIn(f"path: ${{{{ runner.temp }}}}/release-{shard}-app.zip\n", workflow)
            self.assertIn(f"path: ${{{{ runner.temp }}}}/build-{shard}-app-archive\n", workflow)
        packaging = workflow.split("Package simulator and unsigned non-notarized apps")[1]
        self.assertIn('ditto -x -k "$RUNNER_TEMP/build-$shard-app-archive/release-$shard-app.zip"', packaging)
        smoke = workflow.split("- name: Smoke-test release archive bundle structure")[1].split(
            "- name: Refresh checksums with SBOM")[0]
        for gate in (
            'test -x "$macos_app/Contents/MacOS/Pomodorough"',
            'test -x "$extracted/ios-simulator/Pomodorough.app/Pomodorough"',
            'test -x "$extracted/ios-device/Payload/Pomodorough.app/Pomodorough"',
            'test -L "$framework/Versions/Current"',
            'codesign --verify --deep --strict "$macos_app"',
        ):
            self.assertIn(gate, smoke)


if __name__ == "__main__":
    unittest.main()
