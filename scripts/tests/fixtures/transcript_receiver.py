"""Fixed local receiver for the design test. Never installed with Stillnote."""
import json
from pathlib import Path
import sys
import time
import uuid

event = json.load(sys.stdin)
assert set(event) == {"version", "event", "meeting_id", "run_id"}
assert (event["version"], event["event"]) == (1, "transcript_ready")
assert str(uuid.UUID(event["run_id"])).upper() == event["run_id"]
assert "private" not in json.dumps(event).lower()

# Deliberately block, write more than a pipe buffer, and fail on the first invocation.
# The app-model harness must still finish other transcriptions while we wait.
if not Path("entered").exists():
    Path("entered").touch()
    deadline = time.monotonic() + 12
    while not Path("release").exists():
        if time.monotonic() >= deadline:
            sys.exit(24)
        time.sleep(0.02)
    sys.stdout.write("x" * 200000)
    sys.stderr.write("x" * 200000)
    sys.exit(23)
