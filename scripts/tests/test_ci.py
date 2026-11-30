"""Exercise CI's classifier and gate without running any build jobs."""

import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from contextlib import contextmanager
from pathlib import Path

TEST_DIR = Path(__file__).resolve().parent
WORKFLOW = (TEST_DIR.parents[1] / ".github/workflows/ci.yml").read_text()
MAIN_CLASSIFIER = (TEST_DIR / "fixtures/ci-classifier-main.sh").read_text()
OUTPUTS = ("docs_only", "protocol_changed", "swift_core_changed", "app_changed",
           "ui_tests_changed", "ui_only")
HOST_ONLY_PREFIXES = (
    "Sources/HailDaemonKit/",
    "Sources/haild/",
    "Tests/HailDaemonKitTests/",
    "Tests/HailCoachingCommandTests/",
    "Tests/ReplyCLITests/",
    "Tests/LocalIntentEvalTests/",
)
IF_EXPRESSION = re.compile(
    r"^(?P<indent> {4}| {8})if:[ \t]+"
    r"(?:[>|][-+]?\n(?P<block>(?:^(?P=indent) {2}.*\n)+)|(?P<inline>[^\n]+))",
    re.MULTILINE,
)
CLASSIFIER_REFERENCE = (
    r"\bneeds(?:\.changes|\[\s*'changes'\s*\])(?:\.outputs|\[\s*'outputs'\s*\])"
    r"(?:\.([\w-]+)|\[\s*'([\w-]+)'\s*\])"
)


def job_block(job):
    match = re.search(rf"^  {re.escape(job)}:\n((?:^ {{4}}.*\n|^\n)+)", WORKFLOW, re.MULTILINE)
    if match is None:
        raise ValueError(f"No workflow job named {job}")
    return match[1]


def run_block(step):
    # Run the actual workflow shell bodies, with no YAML dependency on the runner.
    match = re.search(
        rf"^      - name: {re.escape(step)}\n"
        r"(?:^ {8}.*\n)*^        run: \|\n((?:^ {10}.*\n|^\n)+)",
        WORKFLOW,
        re.MULTILINE,
    )
    if match is None:
        raise ValueError(f"No literal run block for {step}")
    return textwrap.dedent(match[1])


CLASSIFIER = run_block("Classify changed paths")
GATE = run_block("Require successful path classification and applicable checks")
GATE_JOB = job_block("gate")
GATE_INPUTS = {
    dotted or indexed: variable
    for variable, dotted, indexed in re.findall(
        rf"^ +([A-Z][A-Z_0-9]*): \$\{{\{{\s*{CLASSIFIER_REFERENCE}\s*\}}\}}[ \t]*$",
        GATE_JOB, re.MULTILINE,
    )
}
ENV = {"PATH": os.environ["PATH"], "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def run_shell(script, env, cwd=None):
    return subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
        cwd=cwd, env=ENV | env, capture_output=True, text=True,
    )


def simulator_scheduled(event, outputs):
    match = IF_EXPRESSION.search(job_block("simulator"))
    if match is None:
        raise ValueError("No if expression for the simulator job")
    expression = (match["block"] or match["inline"]).strip().removeprefix("${{").removesuffix("}}")

    # Translate only string comparisons and boolean operators into a Bash test.
    # Context values are passed via quoted variables, with missing outputs empty.
    env = {"GITHUB_EVENT_NAME": event, **{key: outputs.get(key, "") for key in OUTPUTS}}
    references = {"github.event_name": '"$GITHUB_EVENT_NAME"'}
    references.update({f"needs.changes.outputs.{key}": f'"${key}"' for key in OUTPUTS})
    condition = []
    for token in re.split(r"(\s+|&&|\|\||==|!=|[()])", expression):
        if not token.strip():
            continue
        if token in references:
            condition.append(references[token])
        elif token in {"&&", "||", "==", "!=", "(", ")"} or re.fullmatch(r"'[a-z_]+'", token):
            condition.append(token)
        else:
            raise ValueError(f"Unsupported simulator if token: {token!r}")
    result = run_shell("shopt -s nocasematch\n[[ " + " ".join(condition) + " ]]", env)
    if result.returncode not in (0, 1):
        raise ValueError(f"Invalid simulator if expression: {result.stderr}")
    return result.returncode == 0


class ClassifierTests(unittest.TestCase):
    @contextmanager
    def changed_paths(self, paths=(), *, before=()):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            root.mkdir()

            def git(*args):
                subprocess.run(
                    ["git", "-c", "user.name=CI", "-c", "user.email=ci@example.invalid", *args],
                    cwd=root, env=ENV, check=True, capture_output=True,
                )

            def commit(files):
                for name in files:
                    path = root / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text("fixture\n")
                git("add", "-A")
                git("commit", "-qm", "fixture", "--allow-empty")

            git("init", "-q", "--template=")
            commit(before)
            git("update-ref", "refs/remotes/origin/main", "HEAD")
            for name in before:
                (root / name).unlink()
            commit(paths)

            def classify(script=CLASSIFIER, *, event="pull_request", base="main"):
                output = Path(tmp) / "output"
                output.unlink(missing_ok=True)
                result = run_shell(script, {
                    "BASE_REF": base,
                    "GITHUB_EVENT_NAME": event,
                    "GITHUB_OUTPUT": str(output),
                    "RUNNER_TEMP": tmp,
                }, cwd=root)
                values = output.read_text() if output.exists() else ""
                return result, dict(line.split("=", 1) for line in values.splitlines())

            yield classify

    def assert_matches_main(self, paths=(), *, before=()):
        with self.changed_paths(paths, before=before) as classify:
            baseline, expected = classify(MAIN_CLASSIFIER)
            result, outputs = classify()
        self.assertEqual(baseline.returncode, 0, baseline.stderr)
        self.assertEqual(result.returncode, 0, result.stderr)
        outside_host = tuple(path for path in paths if not path.startswith(HOST_ONLY_PREFIXES))
        outside_host_before = tuple(path for path in before if not path.startswith(HOST_ONLY_PREFIXES))
        if (paths, before) != (outside_host, outside_host_before):
            with self.changed_paths(outside_host, before=outside_host_before) as classify:
                baseline, outside_host_outputs = classify(MAIN_CLASSIFIER)
            self.assertEqual(baseline.returncode, 0, baseline.stderr)
            for flag in ("app_changed", "ui_tests_changed"):
                expected[flag] = outside_host_outputs[flag]

        self.assertEqual(outputs, expected)
        expected_simulator = expected["docs_only"] == "false" and (
            expected["app_changed"] == "true" or expected["ui_tests_changed"] == "true"
        )
        self.assertEqual(simulator_scheduled("pull_request", outputs), expected_simulator)

    def test_golden_baseline(self):
        host_only = (
            "Sources/HailDaemonKit/Listener/Endpoint.swift",
            "Sources/haild/main.swift",
            "Tests/HailDaemonKitTests/Fixtures/README.md",
            "Tests/HailCoachingCommandTests/CodecTests.swift",
            "Tests/ReplyCLITests/test_reply.py",
            "Tests/LocalIntentEvalTests/test_intent.py",
        )
        other_paths = (
            ".github/pull_request_template.md",
            ".github/ISSUE_TEMPLATE/config.yml",
            ".github/dependabot.yml",
            ".github/workflows/ci.yml",
            ".github/workflows/other.yml",
            "Apps/Hail-iOS/App.swift",
            "Apps/Hail-iOS/Resources/README.md",
            "Apps/Hail-macOS/App.swift",
            "Native/AEC3/shim.cpp",
            "Sources/HailCore/Client.swift",
            "Sources/HailProtocol/Frame.swift",
            "Sources/HailProtocolFixtures/Example.swift",
            "Sources/hail-protocol-gen/main.swift",
            "Sources/Other/README.md",
            "Sources/HailDaemonKitAdjacent/Client.swift",
            "Sources/haild",
            "Tests/Hail-iOSUITests/Onboarding.swift",
            "Tests/StationUIFixtures/Seed.swift",
            "Tests/HailCoreTests/ClientTests.swift",
            "Tests/Fixtures/README.md",
            "Tests/ReplyCLITestsAdjacent/test_other.py",
            "docs/guide.md",
            "docs/testing/notes.md",
            "docs/testing/example.json",
            "fixtures/frames/sample.json",
            "scripts/verify.sh",
            "scripts/helper.py",
            "scripts/README.md",
            "scripts/check_schema.py",
            "scripts/tests/test_check_schema.py",
            "spikes/acp/README.md",
            "spikes/acp/probe.swift",
            "Brewfile",
            "project.yml",
            ".swiftlint.yml",
            "other/.swiftlint.yml",
            "Package.swift",
            "Package.resolved",
            "Package@swift-6.0.swift",
            "README.md",
            "new-area/new\nfile",
        )
        for path in host_only + other_paths:
            with self.subTest(path=path):
                self.assert_matches_main((path,))
        self.assert_matches_main()
        self.assert_matches_main(host_only)

    def test_golden_baseline_mixed_paths(self):
        for path in (
            "Apps/Hail-iOS/App.swift", "Tests/Hail-iOSUITests/Onboarding.swift",
            ".github/pull_request_template.md", "docs/testing/notes.md",
            "fixtures/frames/sample.json", "Sources/HailProtocol/Frame.swift",
        ):
            with self.subTest(path=path):
                self.assert_matches_main(("Sources/haild/main.swift", path))
                self.assert_matches_main((path, "Tests/HailDaemonKitTests/EndpointTests.swift"))

    def test_golden_baseline_renames_and_deletions(self):
        host = "Sources/HailDaemonKit/Endpoint.swift"
        shared = "Sources/HailCore/Endpoint.swift"
        ui = "Tests/Hail-iOSUITests/Endpoint.swift"
        template = ".github/pull_request_template.md"
        for old, new in ((host, shared), (shared, host), (host, ui), (ui, host), (host, template)):
            with self.subTest(rename=(old, new)):
                self.assert_matches_main((new,), before=(old,))
        for path in (host, shared, ui, template):
            with self.subTest(deletion=path):
                self.assert_matches_main(before=(path,))

    def test_non_pr_events_keep_the_full_matrix(self):
        with self.changed_paths() as classify:
            for event in ("push", "schedule", "workflow_dispatch"):
                with self.subTest(event=event):
                    result, outputs = classify(event=event)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    enabled = {"protocol_changed", "swift_core_changed", "app_changed"}
                    self.assertEqual(outputs, {flag: "true" if flag in enabled else "false" for flag in OUTPUTS})
                    self.assertTrue(simulator_scheduled(event, outputs))
                    self.assertTrue(simulator_scheduled(event, {}))

    def test_simulator_pr_condition_respects_docs_and_missing_flags(self):
        self.assertFalse(simulator_scheduled("pull_request", {}))
        for flag in ("app_changed", "ui_tests_changed"):
            with self.subTest(flag=flag):
                self.assertFalse(simulator_scheduled("pull_request", {"docs_only": "true", flag: "true"}))

    def test_diff_failure_does_not_emit_outputs(self):
        with self.changed_paths() as classify:
            result, outputs = classify(base="missing")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(outputs, {})


class GateTests(unittest.TestCase):
    def assert_gate(self, passes, **overrides):
        env = {
            "GITHUB_EVENT_NAME": "pull_request",
            "CHANGES": "success",
            "VERIFY": "success",
            "SIMULATOR": "skipped",
            "PROTOCOL": "skipped",
            **dict.fromkeys(GATE_INPUTS.values(), "false"),
        }
        env.update(overrides)
        result = run_shell(GATE, {key: value for key, value in env.items() if value is not None})
        self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)

    def test_skipped_simulator_is_accepted_for_inapplicable_prs(self):
        self.assert_gate(True)
        self.assert_gate(True, VERIFY="skipped")

    def test_app_or_ui_changes_require_simulator_success(self):
        for flag in ("APP_CHANGED", "UI_TESTS_CHANGED"):
            with self.subTest(flag=flag):
                self.assert_gate(False, **{flag: "true"})
                self.assert_gate(True, SIMULATOR="success", **{flag: "true"})

    def test_missing_or_invalid_docs_only_blocks_a_skipped_simulator(self):
        for invalid in (None, "", "unknown"):
            with self.subTest(invalid=invalid):
                self.assert_gate(False, DOCS_ONLY=invalid)

    def test_classifier_outputs_used_by_conditions_or_gate_are_validated(self):
        consumers = [GATE_JOB, *(match[0] for match in IF_EXPRESSION.finditer(WORKFLOW))]
        used_outputs = {
            dotted or indexed
            for consumer in consumers
            for dotted, indexed in re.findall(CLASSIFIER_REFERENCE, consumer)
        }
        self.assertTrue(used_outputs)
        self.assertEqual(used_outputs - GATE_INPUTS.keys(), set(), "Missing gate input mappings")
        for output in sorted(used_outputs):
            flag = GATE_INPUTS[output]
            for valid in ("true", "false"):
                with self.subTest(output=output, valid=valid):
                    self.assert_gate(True, SIMULATOR="success", **{flag: valid})
            for invalid in (None, "", "unknown", "0", "False"):
                with self.subTest(output=output, invalid=invalid):
                    self.assert_gate(False, **{flag: invalid})
                    self.assert_gate(False, SIMULATOR="success", **{flag: invalid})

    def test_missing_or_invalid_simulator_result_fails_closed(self):
        for result in (None, "", "unknown", "cancelled", "failure"):
            with self.subTest(result=result):
                self.assert_gate(False, SIMULATOR=result)

    def test_classifier_and_other_checks_still_block_gate_on_failure(self):
        for job in ("CHANGES", "VERIFY", "PROTOCOL"):
            with self.subTest(job=job):
                self.assert_gate(False, **{job: "failure"})

    def test_non_pr_events_require_every_job(self):
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assert_gate(True, GITHUB_EVENT_NAME=event, SIMULATOR="success", PROTOCOL="success")
                self.assert_gate(False, GITHUB_EVENT_NAME=event, PROTOCOL="success")
                self.assert_gate(False, GITHUB_EVENT_NAME=event, SIMULATOR="success")
                self.assert_gate(False, GITHUB_EVENT_NAME=event, SIMULATOR="success",
                                 PROTOCOL="success", VERIFY="skipped")
