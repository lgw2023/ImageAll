"""Isolated synthetic library. Agent responses always project from the allowed source."""
import base64
from datetime import datetime, timedelta
import hashlib
import json
import math
import secrets
import sqlite3

from PIL import Image

from fixtures import generate


class Conflict(Exception):
    pass


def ranking(features, decisions):
    def vector(key):
        return features[key]["vector"]
    positive = [vector(k) for k, v in decisions.items() if v == "yes"]
    negative = [vector(k) for k, v in decisions.items() if v in ("no", "lake")]
    if len(positive) < 2:
        return {}

    # Before any explicit rejection, bound candidate distance by the observed
    # positive spread and retain an exploratory margin for uncertain examples.
    radius = max(math.dist(a, b) for a in positive for b in positive) * 1.25
    def score(point):
        near = min(math.dist(point, p) for p in positive)
        if not negative:
            return radius - near
        return min(math.dist(point, n) for n in negative) - near

    return {key: score(vector(key)) for key in features if not decisions.get(key)}


def evaluate(scores, truth):
    ordered = sorted((key for key in truth if scores.get(key, -1) >= 0),
                     key=lambda k: (-scores[k], k))
    return dict(total=len(ordered), reviewed=min(20, len(ordered)),
                correct=sum(truth[key] for key in ordered[:20]))


def distance_km(lat, lon, point):
    a, b = map(math.radians, (lat, point[0]))
    delta = math.radians(lon - point[1])
    h = math.sin((a-b)/2)**2 + math.cos(a)*math.cos(b)*math.sin(delta/2)**2
    return 12742 * math.asin(math.sqrt(min(1, h)))


def search(rows, filters, token, now):
    coordinates = {"latitude", "longitude", "radiusKm"}
    fields = {"year", "month", "country", "place", "tag", "scene", "kind", "format", "minSeconds", "maxSeconds"}
    if filters.keys() - fields - coordinates:
        raise ValueError("不支持的条件")
    for k, v in filters.items():
        if k in coordinates or k in {"minSeconds", "maxSeconds"}:
            if type(v) not in (float, int) or not math.isfinite(v):
                raise ValueError
        elif k not in {"year", "month"} and (not isinstance(v, str) or not v.strip() or len(v) > 80):
            raise ValueError
    if coordinates.intersection(filters):
        if not coordinates.issubset(filters) or not (-90 <= filters["latitude"] <= 90 and
                -180 <= filters["longitude"] <= 180 and 0 < filters["radiusKm"] <= 20_050):
            raise ValueError("坐标与半径必须完整")
    if filters.get("scene") not in (None, "scene.water", "scene.outdoor"):
        raise ValueError("场景无效")
    if not 0 <= filters.get("minSeconds", 0) <= filters.get("maxSeconds", math.inf):
        raise ValueError("时长无效")
    year, month = filters.get("year", now.year), filters.get("month", 1)
    if type(year) is not int or not 1 <= year < 9999 or type(month) is not int or not 1 <= month <= 12:
        raise ValueError("日期无效")
    start = datetime(year, month, 1).astimezone()
    end = (datetime(year, month+1, 1) if "month" in filters and month < 12
           else datetime(year+1, 1, 1)).astimezone()
    hits, pending, missing = [], [], []
    for row in rows:
        if row["source"] != "旅行":
            continue
        kind = "video" if row["seconds"] else "photo"
        if filters.get("kind", kind) != kind or filters.get("format", row["format"]) != row["format"]:
            continue
        if kind != "video" and ("minSeconds" in filters or "maxSeconds" in filters):
            continue
        if not filters.get("minSeconds", 0) <= row["seconds"] <= filters.get("maxSeconds", math.inf):
            continue
        tag = filters.get("tag")
        state = row["decision"]
        predicted = tag == "海边" and not state and row["suggested"]
        if tag and tag not in row["labels"] and not predicted:
            continue
        scene = filters.get("scene")
        scene_label = {"scene.water": "水域", "scene.outdoor": "户外"}.get(scene)
        inferred = bool(scene and scene_label not in row["labels"])
        if inferred and scene not in row["scenes"]:
            continue
        date = datetime.fromisoformat(row["captured"]) if row["captured"] else None
        if date and not start <= date < end:
            continue
        if any(filters.get(k) and row[k] and row[k] != filters[k] for k in ("country", "place")):
            continue
        unknown = [k for k in ("country", "place") if filters.get(k) and not row[k]]
        if not date:
            unknown.append("captured")
        if "radiusKm" in filters:
            point = row.get("point")
            if point is None:
                unknown.append("coordinates")
            elif distance_km(filters["latitude"], filters["longitude"], point) > filters["radiusKm"]:
                continue
        if unknown:
            missing.append(unknown)
            continue
        ref = (row["id"] if token is None else
               hashlib.blake2s(row["id"].encode(), key=token.encode()[:32], digest_size=12).hexdigest())
        item = {k: row[k] for k in ("captured", "country", "place", "format", "width", "height", "seconds")}
        item.update(ref=ref, kind=kind, confirmedTags=row["labels"], available=True,
                    suggestedTags=(["海边"] if row["suggested"] else []) + ([scene_label] if inferred else []),
                    evidence=["拍摄时间", "已确认地点" if row["place"] else "地点未知",
                              "个人模型推测" if predicted else "人工标签" if tag else "媒体信息"])
        if scene:
            item["evidence"].append(("通用模型推测 · " if inferred else "人工标签 · ") + scene_label)
        if "radiusKm" in filters:
            item["evidence"].append("坐标在指定半径内")
        (pending if predicted or inferred else hits).append(item)

    hits.sort(key=lambda x: x["captured"])
    trips = []
    for item in hits:
        if (not trips or trips[-1]["place"] != item["place"] or
                datetime.fromisoformat(item["captured"]) - datetime.fromisoformat(trips[-1]["last"]) > timedelta(days=3)):
            trips.append(dict(place=item["place"], first=item["captured"], photos=0, videos=0, refs=[]))
        group = trips[-1]
        group["last"] = item["captured"]
        group[item["kind"]+"s"] += 1
        group["refs"].append(item["ref"])
    return dict(interval=[start.isoformat(), end.isoformat()], filters=filters,
                grouping="按地点和相邻拍摄间隔不超过三天推断，行程边界待确认",
                trips=trips, matches=hits, pending=pending, missing=missing)


class Catalog:
    def __init__(self, root):
        self.root = root
        self.db = sqlite3.connect(root / "state.db")
        self.db.execute("CREATE TABLE IF NOT EXISTS library (id INTEGER PRIMARY KEY, body TEXT)")
        existing = self.db.execute("SELECT body FROM library WHERE id=1").fetchone()
        if not existing:
            items, truth = generate(root)
            self.save(dict(items=items, truth=truth, seen=[], baseline={r["id"]: r["decision"] for r in items
                                                                        if r["source"] == "旅行"}))
        self.token = ""
        self.filters = None
        self.selected = set()
        self.preview = False
        self.original = False
        self.features = None

    def save(self, state):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO library VALUES(1, ?)", (json.dumps(state),))

    def load(self):
        return json.loads(self.db.execute("SELECT body FROM library WHERE id=1").fetchone()[0])

    def rows(self, state):
        if self.features is None and (self.root / "features.json").is_file():
            self.features = json.loads((self.root / "features.json").read_text())
        features = self.features or {}
        decisions = {r["id"]: r["decision"] for r in state["items"] if r["source"] == "旅行"}
        scores = ranking(features, decisions) if features else {}
        rows = []
        for row in state["items"]:
            key = row["id"]
            labels = row["tags"] + {"yes": ["海边"], "lake": ["湖景"]}.get(row["decision"], [])
            rows.append(dict(row, suggested=scores.get(key, -1) >= 0, labels=labels,
                             scenes=features.get(key, {}).get("scenes", [])))
        return rows, scores

    def handle(self, role, action, body):
        state = self.load()
        items = state["items"]
        index = {r["id"]: r for r in items}
        key = body.get("id", "")
        if role == "agent":
            if not self.token:
                raise PermissionError
            rows, _ = self.rows(state)
            if action == "access":
                return {"allowed": True}
            if action == "query":
                result = search(rows, body, self.token, datetime.now())
                if self.filters != body:
                    self.selected.clear()
                    self.preview = self.original = False
                self.filters = body.copy()
                return result
            if action == "selection" and self.filters is not None:
                return {"refs": [m["ref"] for m in search(rows, self.filters, self.token, datetime.now())["matches"]
                                 if m["ref"] in self.selected], "preview": self.preview, "original": self.original}
            if action not in ("preview", "original") or self.filters is None:
                raise PermissionError
            approved = self.approved(rows)
            if key not in approved or not (self.original if action == "original" else self.preview):
                raise PermissionError
            return self.media(index[approved[key]], action == "original")
        if role not in ("mac", "phone"):
            raise PermissionError
        if role == "phone" and action in ("edit", "preview", "play") and index[key]["source"] == "私密":
            raise PermissionError
        if action == "edit":
            row = index[key]
            op = body["op"]
            if op in state["seen"]:
                return {}
            if body["base"] != row["version"]:
                raise Conflict
            field, value = body["field"], body["value"]
            if not isinstance(value, str):
                raise ValueError
            if field == "decision" and value in ("yes", "no", "lake"):
                row["decision"] = value
            elif field == "favorite" and value in ("yes", "no"):
                row["favorite"] = value == "yes"
            elif field == "album" and len(value) <= 40:
                row["album"] = value.strip()
            elif field == "tag" and 0 < len(value.strip()) <= 40 and value.strip() not in ("海边", "湖景"):
                tag = value.strip()
                if tag in row["tags"]:
                    row["tags"].remove(tag)
                else:
                    row["tags"].append(tag)
            else:
                raise ValueError
            row["version"] += 1
            state["seen"].append(op)
            self.save(state)
            self.selected.clear()
            self.preview = self.original = False
            return {}
        if action in ("preview", "play"):
            return self.media(index[key], action == "play")
        if role == "phone" and action == "share":
            if "phone" not in index:
                items.append(dict(id="phone", source="iPhone", place="曼谷", country="泰国",
                                  captured=datetime.now().astimezone().isoformat(), imported="",
                                  width=960, height=540, seconds=0, format="jpg", decision="", tags=[],
                                  favorite=False, album="", version=0))
                self.write_phone("previews", body)
                self.save(state)
            return {}
        if role == "phone" and action == "transfer" and state.get("requested"):
            self.write_phone("originals", body)
            index["phone"]["imported"] = datetime.now().astimezone().isoformat()
            state["requested"] = False
            self.save(state)
            return {}
        if role == "mac":
            if action == "discover" and body:
                rows, _ = self.rows(state)
                result = search(rows, body, None, datetime.now())
                return dict(confirmed=[m["ref"] for m in result["matches"]],
                            pending=[m["ref"] for m in result["pending"]], missing=len(result["missing"]))
            if action == "folder" and "pier" not in index:
                # Only the fixed, generated source can be connected in a synthetic session.
                path = self.root / "day-trip" / "pier.jpg"
                if path.is_symlink() or path.parent.is_symlink():
                    raise PermissionError
                with Image.open(path) as image:
                    image.resize((400, 225)).save(self.root / "previews/pier.jpg", quality=85)
                    items.append(dict(id="pier", source="一日游文件夹", place="清迈", country="泰国",
                                      captured=datetime.now().astimezone().isoformat(),
                                      imported=datetime.now().astimezone().isoformat(),
                                      width=image.width, height=image.height, seconds=0, format="jpg",
                                      decision="", tags=[], favorite=False, album="", version=0))
                self.save(state)
                return {}
            if action == "import" and not index["phone"]["imported"]:
                state["requested"] = True
                self.save(state)
                return {}
            if action in ("grant", "revoke"):
                self.token = secrets.token_hex(24) if action == "grant" else ""
                self.filters = None
                self.selected.clear()
                self.preview = self.original = False
                return {}
            if action == "approve" and self.token and self.filters is not None:
                rows, _ = self.rows(state)
                allowed = self.references(rows)
                selected = set(body["refs"])
                if not selected <= allowed.keys() or not selected:
                    raise PermissionError
                self.selected = selected
                self.preview = body["preview"] is True
                self.original = body["original"] is True
                return {}
        if action != "state":
            raise PermissionError
        rows, scores = self.rows(state)
        if role == "phone":
            rows = [row for row in rows if row["source"] != "私密"]
        response = dict(items=[{k: v for k, v in row.items() if k != "point"} for row in rows], ready=bool(self.features), requested=state.get("requested", False))
        if role == "mac":
            before = ranking(self.features, state["baseline"]) if self.features else {}
            response.update(before=evaluate(before, state["truth"]), after=evaluate(scores, state["truth"]),
                            token=self.token, refs=self.references(rows) if self.filters is not None else {},
                            selected=sorted(self.selected), preview=self.preview, original=self.original,
                            query=json.dumps(self.filters, ensure_ascii=False) if self.filters is not None else "")
        return response

    def references(self, rows):
        result = search(rows, self.filters, self.token, datetime.now())
        refs = {r["ref"] for r in result["matches"]}
        mapping = {}
        for row in rows:
            ref = hashlib.blake2s(row["id"].encode(), key=self.token.encode()[:32], digest_size=12).hexdigest()
            if ref in refs:
                mapping[ref] = row["id"]
        return mapping

    def approved(self, rows):
        return {ref: key for ref, key in self.references(rows).items() if ref in self.selected}

    def write_phone(self, folder, body):
        data = base64.b64decode(body["data"], validate=True)
        if not data.startswith(b"\xff\xd8"):
            raise ValueError
        target = self.root / folder / "phone.jpg"
        tmp = target.with_suffix(".tmp")
        tmp.write_bytes(data)
        tmp.replace(target)

    def media(self, row, original):
        directory = "originals" if original else "previews"
        if original and row["id"] == "pier":
            directory = "day-trip"
        suffix = row["format"] if original else "jpg"
        path = self.root / directory / (row["id"]+"."+suffix)
        if path.is_symlink() or path.parent.is_symlink():
            raise PermissionError
        return dict(data=base64.b64encode(path.read_bytes()).decode(), format=suffix)
