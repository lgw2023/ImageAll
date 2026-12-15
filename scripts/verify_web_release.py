#!/usr/bin/env python3
"""Check the tracked Web Companion bundle against an isolated rebuild of one Git commit."""
import argparse
import hashlib
import json
import os
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

# Running the gate must not write __pycache__ into the checked-out source.
_previous_bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    from web_browser_evidence import new_directory, read_summary, require_complete, write_receipt
finally:
    sys.dont_write_bytecode = _previous_bytecode

ROOT = Path(__file__).resolve().parents[1]
WEB = Path("WebCompanionApp")
BUNDLE = Path("ImageAll/Resources/WebCompanionV2")
PUBLIC_PREFIX = "/web-v2/"


def run(*args, cwd=ROOT, capture=False, env=None):
    if not capture:
        print("+", *args, flush=True)
    return subprocess.run(args, cwd=cwd, check=True, text=True, capture_output=capture, env=env).stdout


def inventory(directory):
    if not directory.is_dir():
        raise ValueError(f"Missing build directory: {directory.name}")
    entries = {}
    for path in sorted(directory.rglob("*")):
        relative = path.relative_to(directory).as_posix()
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError(f"Unexpected build entry: {relative}")
        if path.is_file():
            entries[relative] = hashlib.sha256(path.read_bytes()).hexdigest()
    return entries


def verify_manifests(directory, hashes):
    manifest = json.loads((directory / "asset-manifest.json").read_text(encoding="utf-8"))
    if manifest["version"] != 1 or manifest["basePath"] != PUBLIC_PREFIX:
        raise ValueError("Unsupported asset-manifest.json format")
    seen = set()
    for entry in manifest["assets"]:
        path = entry["path"]
        if path in seen or path not in hashes or hashes[path] != entry["sha256"]:
            raise ValueError(f"Duplicate, missing, or checksum-mismatched manifest asset: {path}")
        seen.add(path)
    if seen != hashes.keys() - {"asset-manifest.json"} or manifest["entrypoint"] not in seen:
        raise ValueError("Asset manifest does not cover the complete bundle and entrypoint")

    offline = json.loads((directory / "offline-assets.json").read_text(encoding="utf-8"))
    paths = offline["assets"]
    if offline["version"] != 1 or len(set(paths)) != len(paths):
        raise ValueError("Unsupported offline manifest format or duplicate references")
    for url in paths:
        if not url.startswith(PUBLIC_PREFIX) or url[len(PUBLIC_PREFIX):] not in seen:
            raise ValueError(f"Offline entry does not resolve to the bundled asset: {url}")
    if PUBLIC_PREFIX + manifest["entrypoint"] not in paths:
        raise ValueError("Offline manifest does not contain the entrypoint")
    print(f"Verified {len(seen)} asset digests and {len(paths)} offline references.", flush=True)


def verify_browser(cwd, executable, commit, evidence=None):
    if not (cwd / "playwright.release.config.ts").is_file():
        raise ValueError("This commit does not contain the optional release browser configuration")
    env = os.environ.copy()
    env.pop("IMAGEALL_RELEASE_CHROMIUM_EXECUTABLE", None)
    env.pop("IMAGEALL_RELEASE_PLAYWRIGHT_JSON", None)
    if executable is not None:
        env["IMAGEALL_RELEASE_CHROMIUM_EXECUTABLE"] = str(executable)
    report = cwd.parent / "playwright-browser-raw.json"
    # The temporary report is mandatory for a smoke run, not just for export.
    env["IMAGEALL_RELEASE_PLAYWRIGHT_JSON"] = str(report)
    if evidence is not None:
        evidence = new_directory(evidence, ROOT)
        evidence.mkdir(mode=0o700, exist_ok=False)

    exit_code = None
    print("Checking the rebuilt Web bundle in Chromium against a synthetic Host.", flush=True)
    try:
        run("npm", "run", "test:e2e", "--", "--config=playwright.release.config.ts", cwd=cwd, env=env)
        exit_code = 0
    except subprocess.CalledProcessError as error:
        exit_code = error.returncode
        raise
    finally:
        summary = read_summary(report)
        if evidence is not None:
            try:
                write_receipt(evidence, summary, commit, exit_code)
            except (OSError, ValueError):
                if exit_code == 0:
                    raise
                print("Warning: could not write browser evidence", file=sys.stderr, flush=True)
            else:
                print(f"Browser evidence: {evidence / 'browser-result.json'}", flush=True)
        if exit_code == 0:
            require_complete(summary)


def verify(ref, *, browser_smoke=False, browser_executable=None, browser_evidence=None):
    commit = run("git", "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}",
                 capture=True).strip()
    print(f"Checking ImageAll Web at {commit}", flush=True)
    run("node", "--version")
    run("npm", "--version")
    with tempfile.TemporaryDirectory(prefix="imageall-web-release-") as temp:
        isolated = Path(temp) / "snapshot"
        isolated.mkdir()
        archive = Path(temp) / "snapshot.tar"
        run("git", "archive", "--format=tar", "-o", str(archive), commit, "--", str(WEB), str(BUNDLE))
        with tarfile.open(archive) as snapshot:
            # Only the selected commit's source and public bundle are restored. Never follow
            # an archived link out to a local development directory or production data.
            if any(not (entry.isfile() or entry.isdir()) for entry in snapshot.getmembers()):
                raise ValueError("The Web snapshot contains a non-file archive entry")
            snapshot.extractall(isolated, filter="data")
        archive.unlink()

        cwd = isolated / WEB
        read_only_bundle = isolated / BUNDLE
        expected = inventory(read_only_bundle)
        verify_manifests(read_only_bundle, expected)
        # The standard Vite configuration empties its output. Retain the tracked bundle
        # separately to ensure no tracked file can silently mask a missing build output.
        read_only_bundle.rename(Path(temp) / "tracked-bundle")
        run("npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund", "--include=dev",
            "--cache", str(Path(temp) / "npm-cache"), cwd=cwd)
        for target in ("typecheck", "test:run", "build"):
            run("npm", "run", target, cwd=cwd)

        generated = inventory(read_only_bundle)
        missing = expected.keys() - generated.keys()
        unexpected = generated.keys() - expected.keys()
        changed = {p for p in expected.keys() & generated.keys() if expected[p] != generated[p]}
        if missing or unexpected or changed:
            for label, paths in (("missing", missing), ("unexpected", unexpected), ("changed", changed)):
                for path in sorted(paths):
                    print(f"  {label}: {path}", file=sys.stderr)
            raise ValueError("Built Web assets differ from the tracked bundle")
        if browser_smoke:
            verify_browser(cwd, browser_executable, commit, browser_evidence)
        print(f"PASS: {len(generated)} bundled files match {commit} byte-for-byte.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD", help="local Git commit or ref to check (default HEAD)")
    parser.add_argument("--browser-smoke", action="store_true",
                        help="also run synthetic session and PWA checks in Chromium")
    parser.add_argument("--browser-executable", type=Path, metavar="PATH",
                        help="installed Chrome/Chromium to use instead of Playwright's Chromium")
    parser.add_argument("--browser-evidence", type=Path, metavar="NEW_DIRECTORY",
                        help="save an allowlisted browser result JSON outside the checkout")
    args = parser.parse_args()
    if args.browser_evidence is not None and not args.browser_smoke:
        parser.error("--browser-evidence requires --browser-smoke")
    if args.browser_executable is not None and not args.browser_smoke:
        parser.error("--browser-executable requires --browser-smoke")
    try:
        browser_executable = args.browser_executable
        if browser_executable is not None:
            browser_executable = browser_executable.expanduser().resolve(strict=True)
            if not browser_executable.is_file() or not os.access(browser_executable, os.X_OK):
                raise ValueError(f"Chromium executable is not an executable file: {browser_executable}")
        browser_evidence = None
        if args.browser_evidence is not None:
            browser_evidence = new_directory(args.browser_evidence, ROOT)
        verify(args.ref, browser_smoke=args.browser_smoke, browser_executable=browser_executable,
               browser_evidence=browser_evidence)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError, tarfile.TarError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
