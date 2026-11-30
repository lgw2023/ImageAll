"""Freeze individually reviewed Commons photos for the ImageAll scene benchmark."""

import argparse
from collections import defaultdict
from hashlib import sha256
from html import unescape
import json
from pathlib import Path
import re


PROTOCOL_SHA = "3c0b2a77d1f47573465d3fde1e866d820f00c49dc468f05725b8996ba18730bd"
CLASSES_SHA = "2affba635eb657e7ca95f4e6cc69bd9fac29ef4c32aeb83cafdfcd06ec6a1ea6"


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def encoded(value):
    return (json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2) + "\n").encode()


def require(condition, message):
    if not condition:
        raise ValueError(message)


def normalized(value):
    return " ".join(unescape(re.sub("<[^>]*>", " ", str(value))).split())


def decisions(root):
    result = {}
    for path in sorted((root / "reviews").glob("*.tsv")):
        for line in path.read_text().splitlines():
            if not line.strip():
                continue
            key, code, note = line.split(" ", 2)
            require(key not in result and code in {"I", "W", "O", "X"} and note.strip(), key)
            result[key] = code, note
    return result


def source_records(root):
    records = {}
    for path in sorted((root / "source").glob("[0-9][0-9][0-9]-*.json")):
        for page in json.loads(path.read_bytes()).get("query", {}).get("pages", []):
            if page.get("imageinfo") and page.get("revisions"):
                records[page["pageid"], page["revisions"][0]["revid"]] = page
    return records


def check_photo(root, row, page):
    photo_id = row["id"]
    info = page["imageinfo"][0]
    meta = {k: normalized(v["value"]) for k, v in info["extmetadata"].items()}
    require(page["title"] == row["title"] and row["original_sha1"] == info["sha1"]
            and row["file_revision"] == info["timestamp"]
            and row["url"] == info["thumburl"].split("?")[0], f"file revision {photo_id}")
    require(info["mime"] == "image/jpeg" and not meta.get("Restrictions")
            and row["author"] == meta["Artist"] and row["credit"] == meta["Credit"]
            and row["source_url"] == info["descriptionurl"], f"attribution {photo_id}")
    url = meta["LicenseUrl"].replace("http://", "https://").rstrip("/")
    require(url == row["license_url"], f"license URL {photo_id}")
    match = re.fullmatch(r"https://creativecommons\.org/licenses/(by|by-sa)/(2\.0|2\.5|3\.0|4\.0)", url)
    name = f"CC {match[1].upper()} {match[2]}" if match else "CC0 1.0"
    require(match or url == "https://creativecommons.org/publicdomain/zero/1.0", url)
    require(row["license"] == name and meta["LicenseShortName"].upper() in
            ({name, "CC0"} if name == "CC0 1.0" else {name}), f"license text {photo_id}")
    require(digest(root / "licenses" / (name.replace(" ", "-") + ".html")) == row["license_sha256"],
            f"legal code {photo_id}")
    if "original_license_record_sha256" in row:
        require(digest(root / "source" / "rights" / f"{photo_id}.html") ==
                row["original_license_record_sha256"], f"external license {photo_id}")
    else:
        require(re.search(r"own work|self.photographed|travail personnel|eigenes werk",
                          row["credit"], re.I), f"unverified origin {photo_id}")
    require(digest(root / "images" / f"{photo_id}.jpg") == row["sha256"], f"image bytes {photo_id}")


def freeze(root, destination):
    require(digest(root / "protocol.json") == PROTOCOL_SHA, "protocol digest")
    require(digest(root / "source" / "places365-categories.txt") == CLASSES_SHA, "class order")
    protocol = json.loads((root / "protocol.json").read_bytes())
    reviews = decisions(root)
    sources = source_records(root)
    groups = defaultdict(list)
    ledger = {}
    seen = set()
    for path in sorted((root / "source").glob("candidates-*.json")):
        label = int(path.stem.split("-")[1])
        for index, row in enumerate(json.loads(path.read_bytes())):
            key = f"{label}.{index}"
            if key not in reviews or reviews[key][0] == "X":
                continue
            code, note = reviews[key]
            require(label == row["label"] and 0 <= label < 365, key)
            identity = {row["id"], row["sha256"], row["original_sha1"]}
            require(seen.isdisjoint(identity), f"duplicate photo {key}")
            seen.update(identity)
            page = sources[row["id"], row["page_revision"]]
            check_photo(root, row, page)
            ledger[row["license_url"]] = row["license_sha256"]
            groups[label].append(dict(row, scene=protocol["labels"][label], visual_review=note,
                                      outdoor=code in {"O", "W"}, water=code == "W"))
    missing = sorted(set(range(365)) - groups.keys())
    require(not missing, f"missing holdout classes {missing}")
    items = []
    for label in sorted(groups):
        def split_key(row):
            return sha256(f"imageall-commons-scene-v1:{row['id']}".encode()).digest()
        for rank, row in enumerate(sorted(groups[label], key=split_key)):
            items.append(dict(row, split="calibration" if rank % 2 else "holdout"))
    for split in ("holdout", "calibration"):
        selected = [r for r in items if r["split"] == split]
        for concept in ("outdoor", "water"):
            require(sum(r[concept] for r in selected) >= (25 if split == "holdout" else 1),
                    f"insufficient {split} {concept} support")
    licenses = encoded(ledger)
    manifest = encoded(dict(revision=protocol["revision"], protocol_sha256=PROTOCOL_SHA,
                            license_sha256=sha256(licenses).hexdigest(), items=items))
    destination.mkdir(exist_ok=True)
    for name, data in (("licenses.json", licenses), ("manifest.json", manifest)):
        path = destination / name
        if path.exists():
            require(path.read_bytes() == data, f"frozen content changed {name}")
        else:
            with path.open("xb") as stream:
                stream.write(data)
    print(json.dumps({"manifest_sha256": sha256(manifest).hexdigest(),
                      "license_sha256": sha256(licenses).hexdigest(), "items": len(items),
                      "holdout": sum(r["split"] == "holdout" for r in items)}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("review_directory", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    freeze(args.review_directory, args.destination)
