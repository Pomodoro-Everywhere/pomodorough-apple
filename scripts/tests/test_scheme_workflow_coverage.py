"""R55-AP05/AP06: every scheme test target runs in CI exactly once per destination.

The checker reads project.yml and the workflows as text, like the other
workflow tests, so it needs no YAML package on the hosted runners.
"""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
TEST_ACTIONS = ("test", "test-without-building")
HOST_PRODUCT = "PomodoroughTestHost.app"
# The release workflow has never run the standalone persisted-state schemes;
# CI runs them on every push and pull request, and both build from the same
# sources as the release apps. Any other scheme must also run in release.
RELEASE_EXEMPT_SCHEMES = frozenset({
    "PersistedStateCompatibility-iOS",
    "PersistedStateCompatibility-macOS",
})
# AP118: these jobs repeat the UI bundle on a second destination (iPhone SE,
# iOS 18). They never count as the run that covers a target.
EXTRA_DESTINATION_JOBS = frozenset({"test-ios-18-se"})


def yaml_block(text: str, header: str, indent: int) -> str:
    """Body of the first `header:` key at `indent` spaces, up to its next sibling."""
    pad = " " * indent
    match = re.search(
        rf"^{pad}{re.escape(header)}:\n(.*?)(?=^ {{0,{indent}}}[^\s#]|\Z)",
        text,
        re.MULTILINE | re.DOTALL,
    )
    return match.group(1) if match else ""


def child_blocks(text: str, indent: int) -> dict[str, str]:
    pad = " " * indent
    pattern = rf"^{pad}([A-Za-z0-9_.-]+):\n(.*?)(?=^ {{0,{indent}}}[^\s#]|\Z)"
    return {name: body for name, body in re.findall(pattern, text, re.MULTILINE | re.DOTALL)}


def scheme_test_targets(project: str) -> dict[str, list[str]]:
    schemes = {}
    for name, body in child_blocks(yaml_block(project, "schemes", 0), 2).items():
        targets = yaml_block(yaml_block(body, "test", 4), "targets", 6)
        names = re.findall(r"^        - ([A-Za-z0-9_-]+)\s*$", targets, re.MULTILINE)
        if names:
            schemes[name] = names
    return schemes


def scheme_build_actions(project: str, scheme: str) -> dict[str, str]:
    body = child_blocks(yaml_block(project, "schemes", 0), 2)[scheme]
    targets = yaml_block(yaml_block(body, "build", 4), "targets", 6)
    return dict(re.findall(r"^        ([A-Za-z0-9_-]+): (.+?)\s*$", targets, re.MULTILINE))


def environment(text: str, indent: int) -> dict[str, str]:
    block = yaml_block(text, "env", indent)
    pad = " " * (indent + 2)
    return dict(re.findall(rf"^{pad}([A-Z_][A-Z0-9_]*): (.+?)\s*$", block, re.MULTILINE))


def expand(value: str, variables: dict[str, str]) -> str:
    value = value.strip('"')
    return re.sub(r"\$\{?([A-Z_][A-Z0-9_]*)\}?", lambda m: variables.get(m.group(1), m.group(0)), value)


def xcodebuild_commands(step: str) -> list[str]:
    """Each xcodebuild invocation in a step, with folded lines joined and comments dropped."""
    lines = (line.strip() for line in step.splitlines())
    flat = " ".join(line for line in lines if not line.startswith("#"))
    return [part for part in re.split(r"(?<![\w/-])(?=xcodebuild\s)", flat) if part.startswith("xcodebuild ")]


def ui_shard_selection(command: str, step: str, job_body: str) -> set[str]:
    if '"${ui_shard_args[@]}"' not in command:
        return set()
    shard_call = re.search(
        r'scripts/ui_test_shards\.py\s+--shard\s+"\$\{\{\s*matrix\.shard\s*\}\}"\s+--total\s+(\d+)',
        step,
    )
    matrix = re.search(r"^\s+shard:\s*\[([0-9,\s]+)\]\s*$", job_body, re.MULTILINE)
    if shard_call is None or matrix is None:
        return set()
    total = int(shard_call.group(1))
    declared = [int(item.strip()) for item in matrix.group(1).split(",") if item.strip()]
    if declared != list(range(1, total + 1)):
        return set()
    return {"PomodoroughUITests"}


def test_run(command: str, variables: dict[str, str], step: str = "", job_body: str = "") -> dict | None:
    if not any(re.search(rf"(?:^|\s){action}(?:\s|$)", command) for action in TEST_ACTIONS):
        return None
    scheme = re.search(r"(?:^|\s)-scheme\s+(\S+)", command)
    scheme_name = scheme.group(1).strip('"') if scheme is not None else None
    if scheme_name is None and re.search(r"(?:^|\s)-xctestrun\s+\S+", command):
        xctestrun_scheme = re.search(r"-name\s+'([A-Za-z0-9_-]+)_\*\.xctestrun'", step)
        if xctestrun_scheme is not None:
            scheme_name = xctestrun_scheme.group(1)
    destination = re.search(r'(?:^|\s)-destination\s+("[^"]*"|\S+)', command)
    if scheme_name is None or destination is None:
        return None
    only = {value.split("/")[0] for value in re.findall(r"-only-testing:(\S+)", command)}
    only |= ui_shard_selection(command, step, job_body)
    return {
        "scheme": scheme_name,
        "destination": expand(destination.group(1), variables),
        "only": only,
        "skip": {value for value in re.findall(r"-skip-testing:(\S+)", command) if "/" not in value},
    }


def workflow_test_runs(workflow: str) -> list[dict]:
    """Test commands of a workflow as (job, scheme, destination, selection) records."""
    top = environment(workflow, 0)
    runs = []
    for job, body in child_blocks(yaml_block(workflow, "jobs", 0), 2).items():
        variables = {**top, **environment(body, 4)}
        for step in re.split(r"^      - ", body, flags=re.MULTILINE)[1:]:
            for command in xcodebuild_commands(step):
                run = test_run(command, variables, step=step, job_body=body)
                if run is not None:
                    runs.append({"job": job, **run})
    return runs


def executed_targets(runs: list[dict], schemes: dict[str, list[str]]) -> Counter:
    """How often each (target, destination) pair runs across the commands."""
    counts: Counter = Counter()
    for run in runs:
        targets = schemes.get(run["scheme"], [])
        selected = [t for t in targets if (not run["only"] or t in run["only"]) and t not in run["skip"]]
        for target in selected:
            counts[(target, run["destination"])] += 1
    return counts


def coverage_problems(project: str, workflow: str, exempt: frozenset[str] = frozenset()) -> list[str]:
    schemes = scheme_test_targets(project)
    counts = executed_targets(workflow_test_runs(workflow), schemes)
    problems = []
    covering = [run for run in workflow_test_runs(workflow) if run["job"] not in EXTRA_DESTINATION_JOBS]
    covered = {target for target, _ in executed_targets(covering, schemes)}
    for scheme, targets in sorted(schemes.items()):
        if scheme in exempt:
            continue
        for target in targets:
            if target not in covered:
                problems.append(f"scheme {scheme} test target {target} runs in no job")
    for (target, destination), count in sorted(counts.items()):
        if count > 1:
            problems.append(f"{target} runs {count} times on {destination}")
    return problems


def called_scripts(workflow: str) -> list[Path]:
    names = sorted(set(re.findall(r"\bscripts/([A-Za-z0-9_./-]+\.(?:py|sh))\b", workflow)))
    return [ROOT / "scripts" / name for name in names if (ROOT / "scripts" / name).is_file()]


def unnamed_schemes(project: str, sources: list[str]) -> list[str]:
    named = set()
    for source in sources:
        named.update(re.findall(r"(?<![\w-])-scheme\s+\"?([A-Za-z0-9_-]+)", source))
    return sorted(set(scheme_test_targets(project)) - named)


def mac_host_problems(project: str, workflow: str) -> list[str]:
    """Hosted macOS tests run only in PomodoroughTestHost (R54-APB14, M1)."""
    problems = []
    for run in workflow_test_runs(workflow):
        if "platform=macOS" not in run["destination"]:
            continue
        app_actions = scheme_build_actions(project, run["scheme"]).get("Pomodorough-macOS", "")
        if "test" in app_actions or "all" in app_actions:
            problems.append(f"{run['scheme']} builds Pomodorough-macOS for testing")
        for target in scheme_test_targets(project).get(run["scheme"], []):
            settings = child_blocks(yaml_block(project, "targets", 0), 2).get(target, "")
            host = re.search(r"^        TEST_HOST: (.+)$", settings, re.MULTILINE)
            if host and HOST_PRODUCT not in host.group(1):
                problems.append(f"{target} is hosted outside {HOST_PRODUCT}")
    return problems


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


class SchemeWorkflowCoverageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.project = read(ROOT / "project.yml")
        self.ci = read(WORKFLOWS / "ci.yml")
        self.release = read(WORKFLOWS / "release.yml")

    def test_parser_finds_every_scheme_with_test_targets(self) -> None:
        schemes = scheme_test_targets(self.project)
        self.assertIn("Pomodorough-iOS", schemes)
        self.assertEqual(schemes["Pomodorough-iOS"], ["PomodoroughTests", "PomodoroughUITests"])
        targets = [target for names in schemes.values() for target in names]
        declared = re.findall(r"^  (\w+):\n    (?:#[^\n]*\n    )*type: bundle\.(?:unit-test|ui-testing)$",
                              yaml_block(self.project, "targets", 0), re.MULTILINE)
        self.assertCountEqual(targets, declared)

    def test_every_test_scheme_is_named_by_a_workflow_or_called_script(self) -> None:
        sources = [read(path) for path in sorted(WORKFLOWS.glob("*.yml"))]
        sources += [read(path) for text in list(sources) for path in called_scripts(text)]
        self.assertEqual(unnamed_schemes(self.project, sources), [])

    def test_ci_runs_every_scheme_test_target_exactly_once_per_destination(self) -> None:
        self.assertEqual(coverage_problems(self.project, self.ci), [])

    def test_partial_ci_retries_use_the_ios_build_cache_key(self) -> None:
        jobs = child_blocks(yaml_block(self.ci, "jobs", 0), 2)
        build = jobs["build-ios"]
        self.assertEqual(environment(build, 4)["IOS_PRODUCTS_KEY"],
                         "ci-ios-products-v1-${{ github.run_id }}-${{ github.run_attempt }}")
        self.assertIn("products-key: ${{ env.IOS_PRODUCTS_KEY }}", yaml_block(build, "outputs", 4))
        self.assertIn("path: /tmp/ios-test-products\n          key: ${{ env.IOS_PRODUCTS_KEY }}", build)
        for name in ("build-and-test", "test-ios-ui", "test-ios-18-se"):
            with self.subTest(job=name):
                self.assertIn(
                    "path: /tmp/ios-test-products\n"
                    "          key: ${{ needs.build-ios.outputs.products-key }}\n"
                    "          fail-on-cache-miss: true",
                    jobs[name],
                )

    def test_partial_release_retries_use_the_ios_build_cache_key(self) -> None:
        jobs = child_blocks(yaml_block(self.release, "jobs", 0), 2)
        build = jobs["build-ios-tests"]
        self.assertEqual(environment(build, 4)["IOS_PRODUCTS_KEY"],
                         "release-ios-products-v1-${{ github.run_id }}-${{ github.run_attempt }}")
        self.assertIn("products-key: ${{ env.IOS_PRODUCTS_KEY }}", yaml_block(build, "outputs", 4))
        self.assertIn("path: /tmp/ios-test-products\n          key: ${{ env.IOS_PRODUCTS_KEY }}", build)
        for name in ("test-ios", "test-ios-ui"):
            with self.subTest(job=name):
                self.assertIn(
                    "path: /tmp/ios-test-products\n"
                    "          key: ${{ needs.build-ios-tests.outputs.products-key }}\n"
                    "          fail-on-cache-miss: true",
                    jobs[name],
                )

    def test_release_runs_every_scheme_test_target_exactly_once_per_destination(self) -> None:
        self.assertEqual(coverage_problems(self.project, self.release, RELEASE_EXEMPT_SCHEMES), [])

    def test_hosted_macos_tests_stay_in_the_test_host(self) -> None:
        self.assertEqual(mac_host_problems(self.project, self.ci), [])
        self.assertEqual(mac_host_problems(self.project, self.release), [])


class SchemeWorkflowCoverageMutationTests(unittest.TestCase):
    """Each mutant of the real files must be reported (R55-AP05/AP06)."""

    def setUp(self) -> None:
        self.project = read(ROOT / "project.yml")
        self.ci = read(WORKFLOWS / "ci.yml")
        self.release = read(WORKFLOWS / "release.yml")

    def mutate(self, text: str, old: str, new: str) -> str:
        self.assertIn(old, text)
        return text.replace(old, new, 1)

    def drop_step(self, workflow: str, name: str) -> str:
        match = re.search(rf"^      - name: {re.escape(name)}\n.*?(?=^      - |^  \S|\Z)",
                          workflow, re.MULTILINE | re.DOTALL)
        self.assertIsNotNone(match, name)
        assert match is not None
        return workflow.replace(match.group(0), "", 1)

    def test_dropped_mac_command_step_is_reported(self) -> None:
        for workflow, exempt in ((self.ci, frozenset()), (self.release, RELEASE_EXEMPT_SCHEMES)):
            mutated = self.drop_step(workflow, "Test macOS commands")
            self.assertIn("scheme Pomodorough-macOS-Commands test target PomodoroughMacCommandTests runs in no job",
                          coverage_problems(self.project, mutated, exempt))

    def test_dropped_watch_step_is_reported(self) -> None:
        for workflow, exempt in ((self.ci, frozenset()), (self.release, RELEASE_EXEMPT_SCHEMES)):
            problems = coverage_problems(self.project, self.drop_step(workflow, "Test watchOS"), exempt)
            self.assertIn("scheme Pomodorough-watchOS test target PomodoroughWatchTests runs in no job", problems)
            self.assertIn("scheme Pomodorough-watchOS test target PomodoroughWatchUITests runs in no job", problems)

    def test_unnamed_scheme_is_reported(self) -> None:
        mutated = self.ci.replace("-scheme Pomodorough-watchOS", "-scheme Pomodorough-iOS")
        release = self.release.replace("-scheme Pomodorough-watchOS", "-scheme Pomodorough-iOS")
        self.assertEqual(unnamed_schemes(self.project, [mutated, release]), ["Pomodorough-watchOS"])

    def test_duplicated_ui_bundle_is_reported(self) -> None:
        mutated = self.mutate(self.ci, "            -skip-testing:PomodoroughUITests \\\n", "")
        self.assertEqual(
            coverage_problems(self.project, mutated),
            ["PomodoroughUITests runs 2 times on platform=iOS Simulator,id=${{ steps.ios-sim.outputs.udid }}"],
        )
        mutated = self.mutate(self.ci, '            "${ui_shard_args[@]}" \\\n            test-without-building\n'
                              "\n      - name: Verify UI result bundle presence",
                              "            test-without-building\n\n      - name: Verify UI result bundle presence")
        self.assertEqual(
            coverage_problems(self.project, mutated),
            ["PomodoroughTests runs 2 times on platform=iOS Simulator,id=${{ steps.ios-sim.outputs.udid }}"],
        )

    def test_dropped_ui_job_is_not_hidden_by_the_se_job(self) -> None:
        mutated = self.drop_step(self.ci, "Test iOS UI bundle with bounded finalization")
        self.assertEqual(coverage_problems(self.project, mutated),
                         ["scheme Pomodorough-iOS test target PomodoroughUITests runs in no job"])

    def test_mac_tests_hosted_in_the_real_app_are_reported(self) -> None:
        mutated = self.mutate(self.project, "        PomodoroughMacTestHost: [test]\n", "")
        mutated = self.mutate(mutated, "        Pomodorough-macOS: [run, profile, analyze, archive]\n",
                              "        Pomodorough-macOS: all\n")
        self.assertIn("Pomodorough-macOS builds Pomodorough-macOS for testing", mac_host_problems(mutated, self.ci))
        hosted = self.mutate(self.project, "PomodoroughTestHost.app/Contents/MacOS/PomodoroughTestHost",
                             "Pomodorough.app/Contents/MacOS/Pomodorough")
        self.assertTrue(mac_host_problems(hosted, self.ci))
