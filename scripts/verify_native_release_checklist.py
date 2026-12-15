#!/usr/bin/env python3
"""Validate static native release checklist references without launching Xcode or tests."""
import argparse
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DOC = ROOT / "docs/NATIVE-RELEASE-CHECKLIST.md"
PROJECT = ROOT / "ImageAll.xcodeproj"
SELECTOR = re.compile(r"ImageAllTests\.([A-Za-z_]\w*)/(test[A-Za-z0-9_]+)")
TEST_CLASS = re.compile(r"^(?:final )?class (\w+): XCTestCase\b", re.MULTILINE)


def read_selectors(markdown):
    blocks = re.findall(r"^```xctest-selectors\n(.*?)^```$", markdown, re.MULTILINE | re.DOTALL)
    selectors = [line.strip() for block in blocks for line in block.splitlines() if line.strip()]
    if not selectors or len(set(selectors)) != len(selectors):
        raise ValueError("Missing or duplicated XCTest selectors")
    if any(not SELECTOR.fullmatch(selector) for selector in selectors):
        raise ValueError("Invalid selector in xctest-selectors block")
    return selectors


def check_links(markdown):
    links = re.findall(r"\]\(([^\s)]+)\)", markdown)
    if not links:
        raise ValueError("No local evidence links")
    for link in links:
        target = (DOC.parent / link.split("#", 1)[0]).resolve(strict=True)
        if not target.is_relative_to(ROOT) or not target.is_file():
            raise ValueError(f"Invalid local evidence link: {link}")
    return len(links)


def pbx_object(text, identifier):
    match = re.search(rf"^\t\t{re.escape(identifier)} /\* [^\n]+ \*/ = \{{\n(.*?)^\t\t\}};",
                      text, re.MULTILINE | re.DOTALL)
    if not match:
        raise ValueError(f"Missing Xcode project object: {identifier}")
    return match[1]


def xcode_test_sources():
    scheme = ET.parse(PROJECT / "xcshareddata/xcschemes/ImageAll.xcscheme")
    testables = scheme.findall("./TestAction/Testables/TestableReference")
    references = [reference for test in testables if test.get("skipped") == "NO"
                  for reference in test.findall("./BuildableReference")
                  if reference.get("BlueprintName") == "ImageAllTests"
                  and reference.get("BuildableName") == "ImageAllTests.xctest"
                  and reference.get("ReferencedContainer") == "container:ImageAll.xcodeproj"]
    if len(references) != 1 or not references[0].get("BlueprintIdentifier"):
        raise ValueError("ImageAll scheme does not enable the ImageAllTests bundle")
    project = (PROJECT / "project.pbxproj").read_text(encoding="utf-8")
    target = pbx_object(project, references[0].attrib["BlueprintIdentifier"])
    if 'productType = "com.apple.product-type.bundle.unit-test";' not in target:
        raise ValueError("ImageAllTests is not a unit test target")
    phase_id = re.search(r"\b(\w+) /\* Sources \*/,", target)
    if phase_id is None:
        raise ValueError("ImageAllTests has no Sources phase")
    phase = pbx_object(project, phase_id[1])
    if "isa = PBXSourcesBuildPhase;" not in phase:
        raise ValueError("ImageAllTests Sources phase is invalid")
    return set(re.findall(r"/\* ([\w.-]+\.swift) in Sources \*/", phase))


def coherent_selectors(markdown):
    selectors = read_selectors(markdown)
    sources = xcode_test_sources()
    declarations = set()
    for path in (ROOT / "ImageAllTests").rglob("*.swift"):
        if path.name not in sources:
            continue
        text = path.read_text(encoding="utf-8")
        classes = list(TEST_CLASS.finditer(text))
        for index, cls in enumerate(classes):
            end = classes[index + 1].start() if index + 1 < len(classes) else len(text)
            methods = re.findall(r"^    func (test\w+)\(", text[cls.end():end], re.MULTILINE)
            declarations.update(f"ImageAllTests.{cls[1]}/{method}" for method in methods)
    missing = set(selectors) - declarations
    if missing:
        raise ValueError(f"Selectors not found in ImageAllTests Sources: {', '.join(sorted(missing))}")
    return selectors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--print-selectors", action="store_true", help="print only the validated XCTest list")
    args = parser.parse_args()
    try:
        markdown = DOC.read_text(encoding="utf-8")
        count = check_links(markdown)
        selectors = coherent_selectors(markdown)
    except (OSError, ValueError, ET.ParseError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1
    if args.print_selectors:
        print(",".join(selectors))
    else:
        print(f"PASS: {len(selectors)} XCTest selectors and {count} local links; no tests were run.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
