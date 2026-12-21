"""Run the packaged command contract against an isolated, synthetic legacy library."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest


@unittest.skipUnless(os.environ.get("STILLNOTE_CLI"), "run through scripts/check-skill.sh")
class CommandContract(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.cli = Path(os.environ["STILLNOTE_CLI"]).resolve()
        self.env = dict(os.environ, STILLNOTE_DATA_DIR=str(self.root), STILLNOTE_DISABLE_KEYCHAIN="1")
        self.db = self.root / "stillnote.sqlite3"
        self.connection = sqlite3.connect(self.db)
        self.addCleanup(self.connection.close)
        with self.connection as db:
            db.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY, data TEXT)")
            db.execute("CREATE TABLE meetings (id TEXT PRIMARY KEY, data TEXT)")
            db.execute("CREATE TABLE categories (id TEXT PRIMARY KEY, data TEXT)")
            db.execute("INSERT INTO categories VALUES ('tag', ?)", (json.dumps(
                dict(id="tag", name="Product", color="blue", position=0)),))
            timestamp = "2026-09-08T15:04:05.100+00:00"
            self.meeting = dict(id="aa11", title="Planning", created_at=timestamp, updated_at=timestamp,
                                duration=450, tag_ids=["tag"], notes="Private note")
            db.execute("INSERT INTO meetings VALUES ('aa11', ?)", (json.dumps(self.meeting),))

    def invoke(self, *args, status=0, structured=True):
        command = subprocess.run([self.cli, *args], env=self.env, cwd=self.root, timeout=10,
                                 text=True, capture_output=True, stdin=subprocess.DEVNULL)
        self.assertEqual(command.returncode, status, (command.stdout, command.stderr))
        if not structured:
            self.assertEqual(command.stdout if status else command.stderr, "")
            return command.stderr if status else command.stdout
        self.assertEqual(command.stderr, "")
        obj = json.loads(command.stdout)
        self.assertEqual(obj["ok"], status == 0)
        if status:
            self.assertNotIn("result", obj)
        return obj

    def test_output_examples(self):
        result = self.invoke("list", "--json")["result"]
        self.assertEqual(result["total"], len(result["meetings"]))
        for command in [("show",), ("summary", "show")]:
            detail = self.invoke(*command, "aa11", "--json")["result"]
            self.assertEqual(detail["tags"], ["Product"])
            for key in ("summary", "error", "segments"):
                self.assertNotIn(key, detail)
        error = self.invoke("show", "missing", "--json", status=4)
        self.assertEqual(error["code"], "not_found")
        self.assertIn(error["message"], self.invoke("show", "missing", status=4, structured=False))
        self.assertIn(error["hint"], self.invoke("show", "missing", status=4, structured=False))
        self.assertEqual(self.invoke("list", "--bad", "--json", status=2)["code"], "usage")
        self.assertIn("Unknown option", self.invoke("list", "--bad", status=2, structured=False))

    def test_parser_streams(self):
        for args in [("list", "--json", "--json"), ("help", "unknown", "--json"),
                     ("show", "aa11", "--speaker=A", "--speaker", "B", "--json"),
                     ("list", "--timeout=2", "--timeout", "1", "--json"),
                     ("record", "discard", "--help", "--help", "--json"),
                     ("transcript", "replace", "a", "b", "--all", "--all", "--json")]:
            self.assertEqual(self.invoke(*args, status=2)["code"], "usage")
        self.assertIn("Unknown help topic", self.invoke("help", "unknown", status=2, structured=False))
        self.assertIn("Unknown option", self.invoke("list", "--speaker", "--json", "--bad",
                                                   status=2, structured=False))
        self.assertIn("at most", self.invoke("show", "aa11", "--", "--json", status=2, structured=False))
        self.assertIn("commands", self.invoke("help", "speaker", "--json")["result"])
        self.assertIn("commands", self.invoke("show", "--help", "--json")["result"])
        self.assertNotIn("hint", self.invoke("list", "--json"))

    def test_projection_does_not_repeat_excluded_content(self):
        self.meeting.update(segments=[dict(id="s1", start=1, end=2, speaker="s", text="Hidden line")],
                            speakers={"s": "Sam"})
        with self.connection as db:
            db.execute("UPDATE meetings SET data=? WHERE id='aa11'", (json.dumps(self.meeting),))
        projected = self.invoke("show", "aa11", "--json", "--segments", "--fields", "summary,segments.id")
        self.assertEqual(projected["result"], {"segments": [{"id": "s1"}]})
        self.assertNotIn("Hidden line", json.dumps(projected))
        self.assertNotIn("Private note", json.dumps(projected))
        error = self.invoke("show", "nope", "--json", "--fields", "id", status=4)
        self.assertEqual(error, self.invoke("show", "nope", "--json", status=4))

    def test_offline_policy(self):
        with self.connection as db:
            db.execute("INSERT INTO settings VALUES (1, ?)", (json.dumps({"cli": {"enabled": False}}),))
        for name in ("list", "status"):
            self.assertEqual(self.invoke(name, "--json", status=3)["code"], "unavailable")
        self.assertTrue(self.invoke("help", "--json")["ok"])
        self.assertEqual(self.invoke("notes", "set", "aa11", "--text", "change", "--json", status=3)["code"],
                         "requires_app")
