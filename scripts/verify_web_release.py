#!/usr/bin/env python3
"""Check the tracked Web Companion bundle against an isolated rebuild of one Git commit."""
import argparse
import hashlib
import json
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WEB = Path("WebCompanionApp")
BUNDLE = Path("ImageAll/Resources/WebCompanionV2")
PUBLIC_PREFIX = "/web-v2/"


def run(*args, cwd=ROOT, capture=False):
    if not capture:
        print("+", *args, flush=True)
    return subprocess.run(args, cwd=cwd, check=True, text=True, capture_output=capture).stdout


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


def verify(ref):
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
        print(f"PASS: {len(generated)} bundled files match {commit} byte-for-byte.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD", help="local Git commit or ref to check (default HEAD)")
    args = parser.parse_args()
    try:
        verify(args.ref)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError, tarfile.TarError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
