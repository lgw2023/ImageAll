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

    def write_raw(self, env, *, outcome, status):
        report = Path(env[REPORT_ENV])
        self.assertEqual(report.parent, self.cwd.parent)
        report.write_text(json.dumps({
            "config": {"credential": SECRET},
            "errors": [{"message": SECRET}] if status == "failed" else [],
            "suites": [{"suites": [{"specs": [
                {"file": f"{self.cwd}/pwa.spec.ts", "line": 7, "title": SECRET,
                 "tests": [{"status": outcome, "results": [{"status": status, "error": SECRET}]}]},
                {"file": "non-release.spec.ts", "line": 8,
                 "tests": [{"status": "expected", "results": [{"status": "passed"}]}]},
            ]}]}],
        }), encoding="utf-8")

    def test_success_reports_only_allowlisted_case(self):
        with patch("verify_web_release.run", side_effect=lambda *_, env, **__:
                   self.write_raw(env, outcome="expected", status="passed")):
            verify_browser(self.cwd, None, COMMIT, self.result)
        result = self.read_result()
        self.assertEqual(result["commit"], COMMIT)
        self.assertEqual(result["runnerExitCode"], 0)
        self.assertTrue(result["reportAvailable"])
        self.assertEqual(result["tests"], [
            {"spec": "pwa.spec.ts", "line": 7, "outcome": "expected", "status": "passed"},
        ])

    def test_failure_records_case_but_does_not_change_original_failure(self):
        failure = subprocess.CalledProcessError(1, ["npm"])

        def fail(*_, env, **__):
            self.write_raw(env, outcome="unexpected", status="failed")
            raise failure

        with patch("verify_web_release.run", side_effect=fail), self.assertRaises(
            subprocess.CalledProcessError
        ) as caught:
            verify_browser(self.cwd, None, COMMIT, self.result)
        self.assertIs(caught.exception, failure)
        result = self.read_result()
        self.assertEqual(result["runnerExitCode"], 1)
        self.assertEqual(result["runnerErrorCount"], 1)
        self.assertEqual(result["tests"][0]["status"], "failed")

    def test_startup_failure_without_playwright_report_is_explicit(self):
        with patch("verify_web_release.run", side_effect=subprocess.CalledProcessError(1, ["npm"])):
            with self.assertRaises(subprocess.CalledProcessError):
                verify_browser(self.cwd, None, COMMIT, self.result)
        result = self.read_result()
        self.assertFalse(result["reportAvailable"])
        self.assertEqual(result["tests"], [])
        self.assertEqual(result["runnerExitCode"], 1)

    def test_default_browser_smoke_ignores_ambient_report_path(self):
        with patch.dict(os.environ, {REPORT_ENV: str(self.result)}):
            with patch("verify_web_release.run") as runner:
                verify_browser(self.cwd, None, COMMIT)
        self.assertNotIn(REPORT_ENV, runner.call_args.kwargs["env"])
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
