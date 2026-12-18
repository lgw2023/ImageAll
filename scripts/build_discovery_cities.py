"""Build the native search resource offline from Natural Earth 10m Populated Places 5.1.2.

Download https://naturalearth.s3.amazonaws.com/5.1.2/10m_cultural/ne_10m_populated_places.zip
Run uv run --with pyshp==2.3.1 scripts/build_discovery_cities.py /path/to/download.zip
Data is public domain. See https://www.naturalearthdata.com/about/terms-of-use/
"""
import hashlib
from pathlib import Path
import sys

import shapefile


def build(archive):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != "cd149186f03d2603e0410da399b980a4357d0ac32d3a2305a49ed3dffcc41d7b":
        raise ValueError("Expected Natural Earth ne_10m_populated_places.zip version 5.1.2")
    rows = []
    with shapefile.Reader(str(archive)) as source:
        for item in source.iterShapeRecords():
            record = item.record
            if record.FEATURECLA in {"Scientific station", "Historic place", "Meteorological Station"}:
                continue
            lon, lat = item.shape.points[0]
            names = [record[key] for key in ("NAME_ZH", "NAME_EN", "NAME", "NAMEASCII", "NAME_ZHT")]
            # Two names include a redundant left-to-right mark in the 5.1.2 DBF.
            aliases = dict.fromkeys(" ".join(name.replace("\u200e", "").split()) for name in names if name and name != "-99")
            region = record.ISO_A2 if len(record.ISO_A2) == 2 else record.ADM0_A3
            if not aliases or not all(name and name.isprintable() for name in aliases) or not region.isalpha():
                raise ValueError(record.NAME)
            rows.append("\t".join([f"{lat:.4f}", f"{lon:.4f}", region, *aliases]))
    target = Path(__file__).resolve().parents[1] / "ImageAll/Resources/Discovery/cities.tsv"
    target.write_text("\n".join(sorted(rows)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    build(Path(sys.argv[1]))
