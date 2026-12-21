"""Run the packaged command contract against an isolated, synthetic legacy library."""

import contextlib
import json
import os
import re
import select
import socket
import threading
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
        reference = Path(__file__).resolve().parents[2] / "skills/stillnote/references/output.md"
        examples = [json.loads(block) for block in re.findall(r"```json\n(.*?)\n```", reference.read_text(), re.S)]
        self.assertIn(self.invoke("notes", "show", "aa11", "--json"), examples)
        page = next(obj for obj in examples if "meetings" in obj and "returned" in obj)
        self.assertEqual(page["count"], len(page["meetings"]))
        self.assertEqual(page["returned"], page["count"])
        detail_example = next(obj for obj in examples if "segment_count" in obj)
        self.assertEqual(page["meetings"][0]["tags"], detail_example["tags"])
        result = self.invoke("list", "--json")["result"]
        self.assertEqual(result["total"], len(result["meetings"]))
        for command in [("show",), ("summary", "show")]:
            detail = self.invoke(*command, "aa11", "--json")["result"]
            self.assertEqual(detail["tags"], ["Product"])
            for key in ("summary", "error", "segments"):
                self.assertNotIn(key, detail)
        error = self.invoke("show", "missing", "--json", status=4)
        self.assertIn(error, examples)
        self.assertEqual(error["code"], "not_found")
        self.assertIn(error["message"], self.invoke("show", "missing", status=4, structured=False))
        self.assertIn(error["hint"], self.invoke("show", "missing", status=4, structured=False))
        self.assertEqual(self.invoke("list", "--bad", "--json", status=2)["code"], "usage")
        self.assertIn("Unknown option", self.invoke("list", "--bad", status=2, structured=False))

    def test_parser_streams(self):
        for args in [("list", "--json", "--json"), ("help", "unknown", "--json"), ("--help", "--help", "--json"),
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
        self.assertEqual(self.invoke("--help", "--json"), self.invoke("help", "--json"))
        self.assertIn("stillnote transcribe cancel", self.invoke("help", "transcribe", structured=False))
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

    def test_settings_are_allowlisted_and_read_only(self):
        defaults = self.invoke("settings", "show", "--json")["result"]
        self.assertEqual(set(defaults), {"transcription", "summary", "cleanup", "cli", "meeting_reminders",
                                         "recording", "speaker_recognition", "tagging"})
        self.assertTrue(defaults["cli"]["enabled"])
        self.assertNotIn("speaker_count", defaults["transcription"])
        settings = {"summary": {"provider": "anthropic", "agent_prompt": "secret-prompt", "api_key": "secret-key"},
                    "transcription": {"mode": "low-memory", "hot_words": ["Jira"]},
                    "cli": {"enabled": True}, "hook": {"path": "private-path"}}
        with self.connection as db:
            db.execute("INSERT INTO settings VALUES (1, ?)", (json.dumps(settings),))
        before = self.db.read_bytes()
        summary = self.invoke("settings", "show", "--section", "summary", "--json")
        self.assertEqual(set(summary["result"]), {"summary"})
        self.assertEqual(summary["result"]["summary"]["provider"], "claude-code")
        all_settings = self.invoke("settings", "show", "--json")
        self.assertEqual(all_settings["result"]["transcription"]["mode"], "low-memory")
        output = json.dumps(all_settings) + self.invoke("settings", "show", structured=False)
        for secret in ("secret-prompt", "secret-key", "private-path", "agent_prompt", "api_key"):
            self.assertNotIn(secret, output)
        self.assertEqual(self.invoke("settings", "show", "--section", "hook", "--json", status=2)["code"], "usage")
        self.assertEqual(self.db.read_bytes(), before)
        self.assertEqual(self.connection.execute("SELECT data FROM settings").fetchone()[0], json.dumps(settings))

    def test_offline_policy(self):
        with self.connection as db:
            db.execute("INSERT INTO settings VALUES (1, ?)", (json.dumps({"cli": {"enabled": False}}),))
        for name in ("list", "status"):
            self.assertEqual(self.invoke(name, "--json", status=3)["code"], "unavailable")
        self.assertEqual(self.invoke("settings", "show", "--json", status=3)["code"], "unavailable")
        self.assertTrue(self.invoke("help", "--json")["ok"])
        self.assertEqual(self.invoke("notes", "set", "aa11", "--text", "change", "--json", status=3)["code"],
                         "requires_app")

    def test_mcp_stdio_reads_and_opt_out(self):
        self.meeting.update(segments=[dict(id="s1", start=1, end=2, speaker="s", text="Private line"),
                                      dict(id="s2", start=3, end=4, speaker="s", text="Second line")],
                            speakers={"s": "Sam"})
        with self.connection as db:
            db.execute("CREATE TABLE speaker_profiles (id TEXT PRIMARY KEY, data TEXT)")
            db.execute("INSERT INTO speaker_profiles VALUES ('p', ?)", (json.dumps(
                dict(id="p", name="Sam", email="sample@example.test", phone="555-0111")),))
            db.execute("UPDATE meetings SET data=? WHERE id='aa11'", (json.dumps(self.meeting),))
        process = subprocess.Popen([self.cli, "mcp"], env=self.env, cwd=self.root,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.close_server, process)
        index = 0

        def request(method, params, notify=False):
            nonlocal index
            index += 1
            message = dict(jsonrpc="2.0", method=method, params=params)
            if not notify:
                message["id"] = index
            process.stdin.write(json.dumps(message).encode() + b"\n")
            process.stdin.flush()
            if notify:
                return
            self.assertTrue(select.select([process.stdout], [], [], 5)[0], method)
            line = process.stdout.readline()
            self.assertTrue(line, method)
            result = json.loads(line)
            self.assertEqual(result["id"], index)
            return result

        def call(name, **kwargs):
            return request("tools/call", dict(name=name, arguments=kwargs))

        started = request("initialize", dict(protocolVersion="2025-11-25", capabilities={},
                                             clientInfo=dict(name="fixture", version="1")))
        self.assertIn("tools", started["result"]["capabilities"])
        request("notifications/initialized", {}, notify=True)
        tools = request("tools/list", {})["result"]["tools"]
        self.assertEqual({tool["name"] for tool in tools}, {"list_meetings", "search_meetings", "get_meeting",
                                                           "get_segments", "list_speakers", "list_actions"})
        for tool in tools:
            self.assertTrue(tool["annotations"]["readOnlyHint"])
            self.assertFalse(tool["inputSchema"]["additionalProperties"])
        for name, arguments, argv in [
            ("list_meetings", {"limit": 1}, ["list", "--limit", "1"]),
            ("get_meeting", {"meeting": "aa11"}, ["show", "aa11"]),
            ("search_meetings", {"query": "Private", "speaker": "Sam"}, ["search", "Private", "--speaker", "Sam"]),
            ("list_actions", {}, ["actions", "list"])
        ]:
            answer = call(name, **arguments)["result"]
            self.assertFalse(answer.get("isError"))
            self.assertEqual(answer["structuredContent"], self.invoke(*argv, "--json")["result"])
            self.assertEqual(json.loads(answer["content"][0]["text"]), answer["structuredContent"])
        segments = call("get_segments", meeting="aa11", speaker="Sam", **{"from": "1", "to": "5", "max_chars": 12})
        self.assertEqual(segments["result"]["structuredContent"]["next_offset"], 1)
        self.assertNotIn("Private note", json.dumps(segments))
        profiles = call("list_speakers")
        self.assertEqual(profiles["result"]["structuredContent"]["speakers"], [{"id": "p", "name": "Sam", "meeting_count": 0}])
        self.assertNotIn("sample@example", json.dumps(profiles))
        for bad in [call("get_meeting"), call("get_segments", meeting="aa11", max_chars=0),
                    call("list_meetings", limit=True), call("list_meetings", limit=101),
                    call("get_meeting", meeting="aa11", paths=True), call("export", out="oops")]:
            self.assertTrue("error" in bad or bad["result"]["isError"], bad)
        self.assertFalse((self.root / "oops").exists())
        self.assertEqual(call("get_meeting", meeting="none")["result"]["structuredContent"]["code"], "not_found")

        # The same initialized client uses the live app when it starts. No cached permissions
        # or library handle can bypass an opt-out on a subsequent tool call.
        expected = self.invoke("list", "--json")["result"]
        reply = dict(code="ok", message="Private rendered text", payload=json.dumps(expected))
        with self.answer_requests([reply]) as requests:
            live = call("list_meetings")
            self.assertEqual(live["result"]["structuredContent"], expected)
            self.assertNotIn("Private rendered text", json.dumps(live))
        self.assertEqual(requests[0]["command"], ["list"])
        with self.connection as db:
            db.execute("INSERT INTO settings VALUES (1, ?)", (json.dumps({"cli": {"enabled": False}}),))
        disabled = call("list_meetings")["result"]
        self.assertTrue(disabled["isError"])
        self.assertEqual(disabled["structuredContent"]["code"], "unavailable")
        process.stdin.close()
        self.assertEqual(process.wait(timeout=5), 0)
        self.assertEqual(process.stdout.read(), b"")
        self.assertEqual(process.stderr.read(), b"")

    @staticmethod
    def close_server(process):
        if process.poll() is None:
            process.kill()
        process.wait(timeout=5)
        for pipe in (process.stdin, process.stdout, process.stderr):
            pipe.close()

    @contextlib.contextmanager
    def answer_requests(self, replies):
        path = self.root / "cli.sock"
        requests = []
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(path))
            server.listen()
            server.settimeout(5)

            def serve():
                for reply in replies:
                    with server.accept()[0] as client, client.makefile("rb") as stream:
                        requests.append(json.loads(stream.readline()))
                        client.sendall(json.dumps(reply).encode() + b"\n")

            worker = threading.Thread(target=serve, daemon=True)
            worker.start()
            try:
                yield requests
            finally:
                worker.join(timeout=6)
                path.unlink(missing_ok=True)
                self.assertEqual(len(requests), len(replies))

    def test_new_options_are_not_silently_ignored_by_an_older_app(self):
        for command, args in [
            ("summarize", ["aa11", "--allow-remote", "--model", "once", "--effort", "low"]),
            ("list", ["--all"]), ("search", ["Planning", "--cursor", "page"]),
            ("show", ["aa11", "--segments", "--from", "1", "--max-chars", "100"])
        ]:
            catalog = self.invoke("help", command, "--json")["result"]
            current = dict(code="ok", message="Help", payload=json.dumps(catalog))
            catalog["commands"][0].update(value_options=[], boolean_options=["allow-remote", "segments"])
            old = dict(code="ok", message="Help", payload=json.dumps(catalog))
            with self.answer_requests([old]) as requests:
                failure = self.invoke(command, *args, "--json", "--timeout", "1", status=3)
            self.assertEqual(failure["code"], "unavailable")
            self.assertEqual([r["command"] for r in requests], [["help"]])
            self.assertEqual(requests[0]["positionals"], [command])
            with self.answer_requests([current, dict(code="ok", message="Accepted")]) as requests:
                self.assertTrue(self.invoke(command, *args, "--json")["ok"])
            self.assertEqual([r["command"] for r in requests], [["help"], [command]])

    def test_wait_uses_fresh_read_connections_without_resubmitting(self):
        def reply(payload):
            return dict(code="ok", message="Receipt", payload=json.dumps(payload))

        snapshot = dict(id="new", status="transcribed", stage="Transcript ready", segment_count=2)
        receipt = reply(dict(id="new", transcribing=True))
        with self.answer_requests([receipt, reply(snapshot)]) as requests:
            result = self.invoke("import", "New file.wav", "--wait", "--json")
        self.assertEqual([r["command"] for r in requests], [["import"], ["show"]])
        self.assertEqual(Path(requests[0]["positionals"][0]).resolve(), (self.root / "New file.wav").resolve())
        self.assertNotIn("wait", requests[0]["flags"])
        self.assertEqual(requests[1]["positionals"], ["new"])
        self.assertEqual(result["result"], snapshot)
        with self.answer_requests([reply(dict(meeting_id="new", transcribing=False))]):
            skipped = self.invoke("record", "stop", "--wait", "--json")
            self.assertFalse(skipped["result"]["transcribing"])
        with self.answer_requests([dict(code="busy", message="Active job")]):
            busy = self.invoke("transcribe", "new", "--wait", "--json", status=5)
            self.assertIn("hint", busy)
        self.assertEqual(self.invoke("record", "stop", "--no-transcribe", "--wait", "--json", status=2)["code"], "usage")
