"""Produce a small, allowlisted receipt for the synthetic browser gate."""
import json
from pathlib import Path

SPECS = {"pwa.spec.ts", "session-isolation.spec.ts"}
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
    if not isinstance(raw, dict):
        return [], 0
    rows = []
    pending = objects(raw.get("suites"))
    while pending:
        suite = pending.pop()
        pending.extend(objects(suite.get("suites")))
        for spec in objects(suite.get("specs")):
            path = spec.get("file")
            line = spec.get("line")
            if not isinstance(path, str) or type(line) is not int or line <= 0:
                continue
            name = Path(path).name
            if name not in SPECS:
                continue
            for test in objects(spec.get("tests")):
                outcome = test.get("status")
                if not isinstance(outcome, str) or outcome not in OUTCOMES:
                    continue
                row = {"spec": name, "line": line, "outcome": outcome}
                results = objects(test.get("results"))
                status = results[-1].get("status") if results else None
                if isinstance(status, str) and status in STATUSES:
                    row["status"] = status
                rows.append(row)
    return sorted(rows, key=lambda row: (row["spec"], row["line"])), len(objects(raw.get("errors")))


def write_receipt(directory, report, commit, exit_code):
    # The raw reporter can include paths and error text. Never export it or browser attachments.
    available = False
    tests, runner_errors = [], 0
    if report.is_file() and not report.is_symlink() and report.stat().st_size <= MAX_REPORT_BYTES:
        try:
            tests, runner_errors = summarize(json.loads(report.read_text(encoding="utf-8")))
            available = bool(tests) or runner_errors > 0
        except (UnicodeError, ValueError):
            pass
    receipt = {
        "schemaVersion": 1,
        "commit": commit,
        "suite": "synthetic-web-release-browser",
        "runnerExitCode": exit_code,
        "reportAvailable": available,
        "runnerErrorCount": runner_errors,
        "tests": tests,
    }
    if directory.resolve(strict=True) != directory:
        raise ValueError("Evidence directory no longer resolves to its original path")
    with (directory / "browser-result.json").open("x", encoding="utf-8") as output:
        json.dump(receipt, output, ensure_ascii=False, indent=2)
        output.write("\n")
    return available
