"""Produce a small, allowlisted receipt for the synthetic browser gate."""
import json
from pathlib import Path

# Playwright's JSON reporter strips the leading @ from each spec tag.
REQUIRED_CASES = {
    "release-session-isolation": "session-isolation.spec.ts",
    "release-pwa-offline-shell": "pwa.spec.ts",
    "release-pwa-media-authorization": "pwa.spec.ts",
}
OUTCOMES = {"expected", "unexpected", "flaky", "skipped"}
STATUSES = {"passed", "failed", "timedOut", "skipped", "interrupted"}
MAX_REPORT_BYTES = 2 * 1024 * 1024


def new_directory(path, repo_root):
    requested = path.expanduser().absolute()
    if requested.name in {"", ".", ".."}:
        raise ValueError("Choose a new evidence directory name")
    parent = requested.parent.resolve(strict=True)
    if not parent.is_dir() or parent != requested.parent:
        raise ValueError("Evidence must have an existing canonical parent without symlinks")
    directory = parent / requested.name
    protected = Path("/Volumes/HDD2").resolve()
    if directory.is_relative_to(repo_root) or directory.is_relative_to(protected):
        raise ValueError("Evidence must be outside the source checkout and the protected media volume")
    if directory.exists() or directory.is_symlink():
        raise FileExistsError("Browser evidence directory must not already exist")
    return directory


def objects(value):
    return [item for item in value if isinstance(item, dict)] if isinstance(value, list) else []


def summarize(raw):
    report = raw if isinstance(raw, dict) else {}
    rows = []
    invalid_markers = 0
    pending = objects(report.get("suites"))
    while pending:
        suite = pending.pop()
        pending.extend(objects(suite.get("suites")))
        for spec in objects(suite.get("specs")):
            tags = spec.get("tags")
            if not isinstance(tags, list):
                continue
            markers = [tag for tag in tags if isinstance(tag, str) and tag in REQUIRED_CASES]
            if not markers:
                continue
            scenario = markers[0]
            path = spec.get("file")
            name = Path(path).name if isinstance(path, str) else None
            if len(markers) != 1 or name != REQUIRED_CASES[scenario]:
                invalid_markers += 1
                continue
            tests = spec.get("tests")
            if not isinstance(tests, list) or not tests or any(not isinstance(test, dict) for test in tests):
                invalid_markers += 1
                continue
            for test in tests:
                outcome = test.get("status")
                attempts = test.get("results")
                results = objects(attempts)
                status = results[-1].get("status") if results else None
                passed = (isinstance(attempts, list) and len(attempts) == 1
                          and test.get("expectedStatus") == "passed"
                          and outcome == "expected" and status == "passed")
                row = {"scenario": scenario, "spec": name, "passed": passed}
                line = spec.get("line")
                if type(line) is int and line > 0:
                    row["line"] = line
                if isinstance(outcome, str) and outcome in OUTCOMES:
                    row["outcome"] = outcome
                if isinstance(status, str) and status in STATUSES:
                    row["status"] = status
                rows.append(row)

    missing, duplicate, not_passed = [], [], []
    for scenario in REQUIRED_CASES:
        matches = [row for row in rows if row["scenario"] == scenario]
        if not matches:
            missing.append(scenario)
        elif len(matches) != 1:
            duplicate.append(scenario)
        elif not matches[0]["passed"]:
            not_passed.append(scenario)

    runner_errors = len(objects(report.get("errors")))
    return {
        "reportAvailable": bool(rows) or runner_errors > 0,
        "runnerErrorCount": runner_errors,
        "tests": sorted(rows, key=lambda row: (row["scenario"], row.get("line", 0))),
        "requiredCases": {
            "complete": not (missing or duplicate or not_passed or invalid_markers or runner_errors),
            "missing": missing,
            "duplicate": duplicate,
            "notPassed": not_passed,
            "invalidMarkerCount": invalid_markers,
        },
    }


def read_summary(report):
    # The raw reporter can include paths and error text. Never export it or browser attachments.
    raw = None
    try:
        if report.is_file() and not report.is_symlink() and report.stat().st_size <= MAX_REPORT_BYTES:
            raw = json.loads(report.read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        pass
    return summarize(raw)


def require_complete(summary):
    cases = summary["requiredCases"]
    if cases["complete"]:
        return
    problems = []
    if not summary["reportAvailable"]:
        problems.append("no usable Playwright report")
    for key, label in (("missing", "missing"), ("duplicate", "duplicate"), ("notPassed", "not passed")):
        if cases[key]:
            problems.append(f"{label}: {', '.join(cases[key])}")
    if cases["invalidMarkerCount"]:
        problems.append("invalid scenario markers")
    if summary["runnerErrorCount"]:
        problems.append("Playwright reported runner errors")
    raise ValueError(f"Synthetic browser smoke incomplete ({'; '.join(problems)})")


def write_receipt(directory, summary, commit, exit_code):
    receipt = {
        "schemaVersion": 1,
        "commit": commit,
        "suite": "synthetic-web-release-browser",
        "runnerExitCode": exit_code,
        "gatePassed": exit_code == 0 and summary["requiredCases"]["complete"],
        **summary,
    }
    if directory.resolve(strict=True) != directory:
        raise ValueError("Evidence directory no longer resolves to its original path")
    with (directory / "browser-result.json").open("x", encoding="utf-8") as output:
        json.dump(receipt, output, ensure_ascii=False, indent=2)
        output.write("\n")
