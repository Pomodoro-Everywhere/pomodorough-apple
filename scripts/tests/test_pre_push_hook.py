from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PRE_PUSH = ROOT / ".githooks" / "pre-push"
PRE_COMMIT = ROOT / ".githooks" / "pre-commit"
ZERO_SHA = "0" * 40


class PrePushHookTests(unittest.TestCase):
    def _make_stub(self, path: Path, marker: Path, rc: int = 0) -> None:
        path.write_text(
            f"#!/usr/bin/env bash\nset -euo pipefail\ncat > {str(marker)!r}.stdin || true\n"
            f"printf '%s\\n' \"$*\" > {str(marker)!r}\nexit {rc}\n",
            encoding="utf-8",
        )
        path.chmod(0o755)

    def _run_hook(self, stdin_text: str, gg_rc: int = 0, check_rc: int = 0) -> tuple[subprocess.CompletedProcess[str], Path, Path]:
        tmp = Path(tempfile.mkdtemp(prefix="pre-push-test-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(tmp)], check=False))
        (tmp / "scripts").mkdir()
        subprocess.run(["git", "init", "-q", str(tmp)], check=True)
        gg_marker = tmp / "gg.ran"
        check_marker = tmp / "check.ran"
        gg_stub = tmp / "gg-pre-push"
        self._make_stub(gg_stub, gg_marker, rc=gg_rc)
        self._make_stub(tmp / "scripts" / "pre_push_check.sh", check_marker, rc=check_rc)
        env = dict(os.environ, GGSHIELD_PRE_PUSH_HOOK=str(gg_stub))
        result = subprocess.run(
            ["bash", str(PRE_PUSH), "upstream", "https://example.invalid/repo.git"],
            cwd=tmp,
            input=stdin_text,
            text=True,
            capture_output=True,
            env=env,
            check=False,
        )
        return result, gg_marker, check_marker

    def test_branch_push_chains_gitguardian_then_runs_local_checks(self) -> None:
        line = f"refs/heads/main {'a' * 40} refs/heads/main {'b' * 40}\n"
        result, gg_marker, check_marker = self._run_hook(line)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(gg_marker.exists())
        self.assertTrue(check_marker.exists())
        self.assertEqual((gg_marker.with_suffix(".ran.stdin")).read_text(encoding="utf-8"), line)

    def test_gitguardian_failure_blocks_before_local_checks(self) -> None:
        line = f"refs/heads/main {'a' * 40} refs/heads/main {'b' * 40}\n"
        result, gg_marker, check_marker = self._run_hook(line, gg_rc=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(gg_marker.exists())
        self.assertFalse(check_marker.exists())

    def test_tag_and_delete_pushes_run_gitguardian_and_skip_local_tests(self) -> None:
        for line in (
            f"refs/tags/v1.0.0 {'a' * 40} refs/tags/v1.0.0 {ZERO_SHA}\n",
            f"(delete) {ZERO_SHA} refs/heads/old {'b' * 40}\n",
        ):
            with self.subTest(line=line):
                result, gg_marker, check_marker = self._run_hook(line)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(gg_marker.exists())
                self.assertFalse(check_marker.exists())

    def test_pre_commit_chains_gitguardian(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            marker = tmp / "gg-commit.ran"
            stub = tmp / "gg-pre-commit"
            self._make_stub(stub, marker, rc=0)
            result = subprocess.run(
                ["bash", str(PRE_COMMIT)],
                env=dict(os.environ, GGSHIELD_PRE_COMMIT_HOOK=str(stub)),
                input="",
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(marker.exists())


if __name__ == "__main__":
    unittest.main()
