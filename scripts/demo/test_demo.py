"""Run with the demo Python. Optional DEMO_FEATURES is the latest native encoder output."""
import json
import os
from pathlib import Path
import tempfile
import unittest

from catalog import Catalog, Conflict, ranking
from run import BASE


class JourneyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=BASE)
        root = Path(self.tmp.name)
        self.library = Catalog(root)
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.library.db.close)
        if "DEMO_FEATURES" in os.environ:
            path = Path(os.environ["DEMO_FEATURES"]).resolve()
            self.assertEqual(path.parent.parent, BASE)
            self.library.features = json.loads(path.read_text())
        else:
            self.library.features = {
                p.stem: dict(vector=[i % 3], scenes=[])
                for i, p in enumerate(sorted((root / "frames").glob("*.jpg")))
            }
        self.call = self.library.handle

    def edit(self, key, value, base=0, field="decision"):
        return dict(id=key, op=f"{key}/{field}/{base}/{value}", field=field, value=value, base=base)

    def test_feedback_to_delivery(self):
        initial = self.call("phone", "state", {})
        self.assertTrue({"beach", "lake"} <= {r["id"] for r in initial["items"] if r["suggested"]})
        self.assertNotIn("private", [i["id"] for i in initial["items"]])
        self.assertNotIn("token", initial)
        self.call("phone", "edit", self.edit("beach", "yes"))
        self.call("phone", "edit", self.edit("lake", "lake"))
        self.call("mac", "grant", {})
        filters = dict(country="泰国", tag="海边")
        result = self.call("agent", "query", filters)
        self.assertEqual([(t["place"], t["photos"], t["videos"]) for t in result["trips"]],
                         [("普吉岛", 1, 1), ("甲米", 1, 1)])
        self.assertEqual(result["missing"], [["country", "captured"]])
        state = self.call("mac", "state", {})
        self.assertEqual(set(state["refs"].values()), {"beach", "sail", "shore", "tide"})
        self.assertEqual({m["ref"] for m in result["matches"]}, set(state["refs"]))
        self.assertNotIn(str(self.library.root), json.dumps(result))
        if "DEMO_FEATURES" in os.environ:
            self.assertEqual(len(result["pending"]), 1)
            print("Native holdout", state["before"], state["after"])
        ref = result["matches"][0]["ref"]
        self.assertRaises(PermissionError, self.call, "agent", "preview", dict(id=ref))
        self.call("mac", "approve", dict(refs=[ref], preview=True, original=False))
        self.assertEqual(self.call("agent", "preview", dict(id=ref))["format"], "jpg")
        self.assertRaises(PermissionError, self.call, "agent", "original", dict(id=ref))
        self.call("mac", "approve", dict(refs=[ref], preview=False, original=True))
        self.assertEqual(self.call("agent", "original", dict(id=ref))["format"], "jpg")
        self.call("mac", "revoke", {})
        self.assertRaises(PermissionError, self.call, "agent", "original", dict(id=ref))
        self.call("mac", "grant", {})
        result = self.call("agent", "query", dict(filters, format="mp4", kind="video", minSeconds=3, maxSeconds=3))
        self.assertEqual(len(result["matches"]), 2)
        self.assertRaises(PermissionError, self.call, "mac", "approve", dict(refs=[ref], preview=True, original=True))

    def test_semantic_filters_stay_local_and_keep_suggestions_separate(self):
        self.call("mac", "grant", {})
        self.library.features["beach"]["scenes"] = ["scene.water"]
        self.library.features["lake"]["scenes"] = ["scene.water"]
        self.call("phone", "edit", self.edit("beach", "yes"))
        self.call("phone", "edit", self.edit("lake", "lake"))
        geo = dict(latitude=7.88, longitude=98.39, radiusKm=5, month=2, tag="海边")
        result = self.call("agent", "query", geo)
        self.assertEqual(len(result["matches"]), 2)
        self.assertTrue(all("point" not in m and "latitude" not in m for m in result["matches"]))
        self.assertNotIn("point", self.call("mac", "state", {})["items"][0])
        self.assertRaises(ValueError, self.call, "agent", "query", dict(radiusKm=5))
        self.assertRaises(PermissionError, self.call, "agent", "discover", geo)
        self.assertRaises(PermissionError, self.call, "phone", "discover", geo)
        local = self.call("mac", "discover", dict(scene="scene.water", month=2, country="泰国"))
        self.assertIn("lake", local["pending"])
        self.assertNotIn("lake", local["confirmed"])
        self.assertEqual(self.call("mac", "discover", dict(geo, kind="video"))["confirmed"], ["sail"])
        self.assertEqual(set(self.call("mac", "state", {})["refs"].values()), {"beach", "sail"})
        local = self.call("mac", "discover", dict(tag="海边", scene="scene.water"))
        self.assertNotIn("lake", local["pending"] + local["confirmed"])

    def test_replay_stale_conflict_and_permissions(self):
        self.call("mac", "folder", {})
        self.assertTrue(self.call("mac", "preview", dict(id="pier"))["data"])
        self.call("mac", "edit", self.edit("pier", "春游", field="album"))
        self.call("phone", "edit", self.edit("pier", "yes", 1, "favorite"))
        pier = next(r for r in self.call("mac", "state", {})["items"] if r["id"] == "pier")
        self.assertEqual((pier["album"], pier["favorite"]), ("春游", True))
        op = self.edit("lake", "lake")
        self.call("phone", "edit", op)
        self.call("mac", "edit", self.edit("lake", "片头", 1, "tag"))
        self.call("phone", "edit", op)
        self.assertRaises(Conflict, self.call, "phone", "edit", self.edit("lake", "yes"))
        self.assertEqual(next(r["labels"] for r in self.call("phone", "state", {})["items"]
                              if r["id"] == "lake"), ["片头", "湖景"])
        self.assertRaises(PermissionError, self.call, "phone", "preview", dict(id="private"))
        self.assertRaises(PermissionError, self.call, "phone", "grant", {})
        self.call("mac", "grant", {})
        self.assertRaises(PermissionError, self.call, "agent", "edit", op)
        self.assertRaises(ValueError, self.call, "agent", "query", {"unknown": "x"})
        self.assertEqual(ranking(self.library.features, {"beach": "yes"}), {})


if __name__ == "__main__":
    unittest.main()
