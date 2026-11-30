"""Exercise CI's classifier and gate without running any build jobs."""

import os
import re
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

WORKFLOW = (Path(__file__).resolve().parents[2] / ".github/workflows/ci.yml").read_text()
OUTPUTS = ("docs_only", "protocol_changed", "swift_core_changed", "app_changed",
           "ui_tests_changed", "ui_only")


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
ENV = {"PATH": os.environ["PATH"], "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}


def run_shell(script, env, cwd=None):
    return subprocess.run(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
        cwd=cwd, env=ENV | env, capture_output=True, text=True,
    )


class ClassifierTests(unittest.TestCase):
    def classify(self, paths=(), *, before=(), event="pull_request", base="main"):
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
            output = Path(tmp) / "output"
            result = run_shell(CLASSIFIER, {
                "BASE_REF": base,
                "GITHUB_EVENT_NAME": event,
                "GITHUB_OUTPUT": str(output),
                "RUNNER_TEMP": tmp,
            }, cwd=root)
            values = output.read_text() if output.exists() else ""
            return result, dict(line.split("=", 1) for line in values.splitlines())

    def assert_paths(self, paths, *enabled, **kwargs):
        result, outputs = self.classify(paths, **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs, {flag: "true" if flag in enabled else "false" for flag in OUTPUTS})

    def test_host_only(self):
        paths = (
            "Sources/HailDaemonKit/Listener/Endpoint.swift",
            "Sources/haild/main.swift",
            "Tests/HailDaemonKitTests/Fixtures/README.md",
            "Tests/HailCoachingCommandTests/CodecTests.swift",
            "Tests/ReplyCLITests/test_reply.py",
            "Tests/LocalIntentEvalTests/test_intent.py",
        )
        for path in paths:
            with self.subTest(path=path):
                self.assert_paths((path,), "swift_core_changed")
        self.assert_paths(paths, "swift_core_changed")

    def test_paths_that_require_the_simulator(self):
        cases = (
            (("Apps/Hail-iOS/Resources/README.md",), ("ui_only",)),
            (("Tests/Hail-iOSUITests/Onboarding.swift", "Tests/StationUIFixtures/Seed.swift"),
             ("swift_core_changed", "ui_tests_changed", "ui_only")),
            (("Sources/HailCore/Client.swift", "Sources/Other/README.md", "project.yml", "Brewfile",
              ".github/workflows/other.yml", "scripts/helper.py", "scripts/verify.sh",
              "scripts/README.md", "Tests/HailCoreTests/ClientTests.swift", "Tests/Fixtures/README.md",
              "Tests/ReplyCLITestsAdjacent/test_other.py"), ("swift_core_changed",)),
            (("Sources/HailProtocol/Frame.swift", "Sources/HailProtocolFixtures/Example.swift",
              "Sources/hail-protocol-gen/main.swift", "Package.swift", "Package@swift-6.0.swift",
              "Package.resolved", ".github/workflows/ci.yml", "scripts/check_schema.py",
              "scripts/tests/test_check_schema.py", ".github/dependabot.yml", "new-area/new\nfile"),
             ("swift_core_changed", "protocol_changed")),
            ((".github/pull_request_template.md", ".github/ISSUE_TEMPLATE/config.yml"), ("docs_only", "ui_only")),
        )
        for paths, other_flags in cases:
            for path in paths:
                with self.subTest(path=path):
                    self.assert_paths((path,), "app_changed", *other_flags)

    def test_other_classified_paths(self):
        self.assert_paths(("README.md", "docs/guide.md"), "docs_only", "ui_only")
        self.assert_paths(("docs/testing/notes.md",), "swift_core_changed")
        self.assert_paths(("fixtures/frames/sample.json",), "swift_core_changed", "protocol_changed")
        self.assert_paths((".swiftlint.yml",), "swift_core_changed")

    def test_mixed_paths(self):
        host = "Sources/haild/main.swift"
        self.assert_paths((host, "Apps/Hail-iOS/App.swift"), "swift_core_changed", "app_changed")
        self.assert_paths((host, "Tests/Hail-iOSUITests/Onboarding.swift"),
                          "swift_core_changed", "app_changed", "ui_tests_changed")
        self.assert_paths((host, ".github/pull_request_template.md"), "swift_core_changed", "app_changed")
        self.assert_paths((host, "README.md"), "swift_core_changed")

    def test_renames_and_deletions(self):
        host = "Sources/HailDaemonKit/Endpoint.swift"
        shared = "Sources/HailCore/Endpoint.swift"
        for old, new in ((host, shared), (shared, host)):
            with self.subTest(old=old, new=new):
                self.assert_paths((new,), "swift_core_changed", "app_changed", before=(old,))
        self.assert_paths((), "swift_core_changed", "app_changed", before=(shared,))
        self.assert_paths((), "swift_core_changed", before=(host,))

    def test_non_pr_events_keep_the_full_matrix(self):
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assert_paths((), "protocol_changed", "swift_core_changed", "app_changed", event=event)

    def test_diff_failure_does_not_emit_outputs(self):
        result, outputs = self.classify(base="missing")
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
            "APP_CHANGED": "false",
            "UI_TESTS_CHANGED": "false",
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

    def test_missing_or_invalid_classifier_outputs_fail_closed(self):
        for flag in ("APP_CHANGED", "UI_TESTS_CHANGED"):
            for invalid in (None, "", "unknown", "0", "False"):
                with self.subTest(flag=flag, invalid=invalid):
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
