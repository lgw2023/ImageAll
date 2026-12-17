"""Synthetic reporter and CLI-boundary tests; no browser or preview server."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from verify_web_release import verify_browser
from web_browser_evidence import new_directory

COMMIT = "a" * 40
REPORT_ENV = "IMAGEALL_RELEASE_PLAYWRIGHT_JSON"
SECRET = "private content that must not appear in the receipt"


class BrowserEvidenceTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.cwd = self.root / "checkout" / "WebCompanionApp"
        self.cwd.mkdir(parents=True)
        (self.cwd / "playwright.release.config.ts").touch()
        self.result = self.root / "evidence"

    def read_result(self):
        output = self.result / "browser-result.json"
        self.assertEqual({path.name for path in self.result.iterdir()}, {output.name})
        text = output.read_text(encoding="utf-8")
        self.assertNotIn(SECRET, text)
        self.assertNotIn(str(self.root), text)
        return json.loads(text)

    def spec(self, marker, name, *, outcome="expected", status="passed"):
        return {"file": f"{self.cwd}/{name}", "line": 42, "title": SECRET, "tags": [marker],
                "tests": [{"expectedStatus": "passed", "status": outcome,
                           "results": [{"status": status, "error": SECRET}]}]}

    def required_specs(self):
        return [
            self.spec("release-session-isolation", "session-isolation.spec.ts"),
            self.spec("release-pwa-offline-shell", "pwa.spec.ts"),
            self.spec("release-pwa-media-authorization", "pwa.spec.ts"),
        ]

    def write_raw(self, env, specs, *, runner_error=False):
        report = Path(env[REPORT_ENV])
        self.assertEqual(report.parent, self.cwd.parent)
        report.write_text(json.dumps({
            "config": {"credential": SECRET},
            "errors": [{"message": SECRET}] if runner_error else [],
            "suites": [{"suites": [{"specs": specs + [self.spec("unmarked-extra", "pwa.spec.ts")]}]}],
        }), encoding="utf-8")

    def successful_runner(self, specs, *, runner_error=False):
        def run(*_, env, **__):
            self.write_raw(env, specs, runner_error=runner_error)
        return patch("verify_web_release.run", side_effect=run)

    def test_success_reports_only_required_cases(self):
        with self.successful_runner(self.required_specs()):
            verify_browser(self.cwd, None, COMMIT, self.result)
        result = self.read_result()
        self.assertEqual(result["commit"], COMMIT)
        self.assertEqual(result["runnerExitCode"], 0)
        self.assertTrue(result["reportAvailable"])
        self.assertTrue(result["gatePassed"])
        self.assertTrue(result["requiredCases"]["complete"])
        self.assertEqual(
            {row["scenario"] for row in result["tests"]},
            {"release-session-isolation", "release-pwa-offline-shell", "release-pwa-media-authorization"},
        )
        self.assertTrue(all(row["passed"] and row["status"] == "passed" for row in result["tests"]))

    def test_failure_records_case_but_does_not_change_original_failure(self):
        failure = subprocess.CalledProcessError(1, ["npm"])
        specs = self.required_specs()
        specs[0] = self.spec("release-session-isolation", "session-isolation.spec.ts",
                             outcome="unexpected", status="failed")

        def fail(*_, env, **__):
            self.write_raw(env, specs, runner_error=True)
            raise failure

        with patch("verify_web_release.run", side_effect=fail), self.assertRaises(
            subprocess.CalledProcessError
        ) as caught:
            verify_browser(self.cwd, None, COMMIT, self.result)
        self.assertIs(caught.exception, failure)
        result = self.read_result()
        self.assertEqual(result["runnerExitCode"], 1)
        self.assertEqual(result["runnerErrorCount"], 1)
        self.assertFalse(result["gatePassed"])
        self.assertEqual(result["requiredCases"]["notPassed"], ["release-session-isolation"])

    def assert_runner_zero_fails_gate(self, specs, message, *, runner_error=False):
        with self.successful_runner(specs, runner_error=runner_error):
            with self.assertRaisesRegex(ValueError, message):
                verify_browser(self.cwd, None, COMMIT, self.result)
        result = self.read_result()
        self.assertEqual(result["runnerExitCode"], 0)
        self.assertFalse(result["gatePassed"])
        self.assertFalse(result["requiredCases"]["complete"])
        return result["requiredCases"]

    def test_missing_case_fails_even_without_evidence_export(self):
        with self.successful_runner(self.required_specs()[:-1]):
            with self.assertRaisesRegex(ValueError, "missing: release-pwa-media-authorization"):
                verify_browser(self.cwd, None, COMMIT)
        self.assertFalse(self.result.exists())

    def test_skip_with_runner_exit_zero_is_not_passed(self):
        specs = self.required_specs()
        specs[0] = self.spec("release-session-isolation", "session-isolation.spec.ts",
                             outcome="skipped", status="skipped")
        cases = self.assert_runner_zero_fails_gate(specs, "not passed: release-session-isolation")
        self.assertEqual(cases["notPassed"], ["release-session-isolation"])

    def test_duplicate_case_does_not_substitute_for_missing_case(self):
        specs = self.required_specs()[:-1]
        cases = self.assert_runner_zero_fails_gate(specs + [specs[1]], "duplicate: release-pwa-offline-shell")
        self.assertEqual(cases["missing"], ["release-pwa-media-authorization"])
        self.assertEqual(cases["duplicate"], ["release-pwa-offline-shell"])

    def test_duplicate_case_fails_even_with_all_cases_present(self):
        specs = self.required_specs()
        cases = self.assert_runner_zero_fails_gate(specs + [specs[0]], "duplicate: release-session-isolation")
        self.assertEqual(cases["missing"], [])
        self.assertEqual(cases["duplicate"], ["release-session-isolation"])

    def test_duplicated_attempts_do_not_count_as_one_passing_execution(self):
        specs = self.required_specs()
        specs[0]["tests"][0]["results"].append({"status": "passed"})
        cases = self.assert_runner_zero_fails_gate(specs, "not passed: release-session-isolation")
        self.assertEqual(cases["notPassed"], ["release-session-isolation"])

    def test_empty_duplicate_marker_record_does_not_hide_invalid_coverage(self):
        specs = self.required_specs()
        cases = self.assert_runner_zero_fails_gate(
            specs + [{**specs[0], "tests": []}], "invalid scenario markers",
        )
        self.assertEqual(cases["invalidMarkerCount"], 1)

    def test_wrong_spec_cannot_claim_required_marker(self):
        specs = self.required_specs()
        specs[0]["file"] = "pwa.spec.ts"
        cases = self.assert_runner_zero_fails_gate(specs, "invalid scenario markers")
        self.assertEqual(cases["invalidMarkerCount"], 1)
        self.assertEqual(cases["missing"], ["release-session-isolation"])

    def test_runner_errors_do_not_pass_when_all_cases_passed(self):
        self.assert_runner_zero_fails_gate(self.required_specs(), "runner errors", runner_error=True)

    def test_startup_failure_without_playwright_report_is_explicit(self):
        with patch("verify_web_release.run", side_effect=subprocess.CalledProcessError(1, ["npm"])):
            with self.assertRaises(subprocess.CalledProcessError):
                verify_browser(self.cwd, None, COMMIT, self.result)
        result = self.read_result()
        self.assertFalse(result["reportAvailable"])
        self.assertEqual(result["tests"], [])
        self.assertEqual(result["runnerExitCode"], 1)
        self.assertFalse(result["gatePassed"])

    def test_missing_report_cannot_pass_even_if_playwright_returns_zero(self):
        with patch("verify_web_release.run"), self.assertRaisesRegex(ValueError, "no usable Playwright report"):
            verify_browser(self.cwd, None, COMMIT)

    def test_browser_smoke_uses_a_temporary_report_ignoring_ambient_path(self):
        with patch.dict(os.environ, {REPORT_ENV: str(self.result)}):
            with self.successful_runner(self.required_specs()) as runner:
                verify_browser(self.cwd, None, COMMIT)
        self.assertEqual(
            Path(runner.call_args.kwargs["env"][REPORT_ENV]), self.cwd.parent / "playwright-browser-raw.json",
        )
        self.assertFalse(self.result.exists())

    def test_existing_and_symlinked_destinations_are_refused(self):
        self.result.mkdir()
        sentinel = self.result / "existing.json"
        sentinel.write_text(SECRET, encoding="utf-8")
        alias = self.root / "alias"
        alias.symlink_to(self.result, target_is_directory=True)
        dangling = self.root / "dangling"
        dangling.symlink_to(self.root / "missing")
        for target, error in ((self.result, FileExistsError), (alias / "new", ValueError),
                              (dangling, FileExistsError), (self.cwd / "new", ValueError)):
            with self.subTest(target=target), self.assertRaises(error):
                new_directory(target, self.cwd.parent)
        self.assertEqual(sentinel.read_text(encoding="utf-8"), SECRET)
        self.assertFalse((self.result / "new").exists())

    def test_cli_does_not_create_bytecode_in_checkout(self):
        scripts = self.cwd.parent / "scripts"
        scripts.mkdir()
        for filename in ("verify_web_release.py", "web_browser_evidence.py"):
            shutil.copyfile(Path(__file__).with_name(filename), scripts / filename)
        env = os.environ.copy()
        env.pop("PYTHONDONTWRITEBYTECODE", None)
        subprocess.run(
            [sys.executable, str(scripts / "verify_web_release.py"), "--help"],
            env=env, check=True, stdout=subprocess.DEVNULL,
        )
        self.assertFalse((scripts / "__pycache__").exists())

    def test_browser_stage_rejects_parent_replaced_after_preflight(self):
        parent = self.root / "safe"
        parent.mkdir()
        verified = new_directory(parent / "evidence", self.cwd.parent)
        parent.rmdir()
        parent.symlink_to(self.root, target_is_directory=True)
        with patch("verify_web_release.run") as runner, self.assertRaises(ValueError):
            verify_browser(self.cwd, None, COMMIT, verified)
        runner.assert_not_called()
        self.assertFalse(self.result.exists())


if __name__ == "__main__":
    unittest.main()
