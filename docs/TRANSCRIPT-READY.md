# Transcript-ready hook design review

## Decision

Keep user code execution off. This change establishes a testable commit point and exercises a
fixed receiver in the development harness. The shipped app has no receiver, configuration,
test button or process launcher for this event. Enabling a user-selected executable requires
a separate review of the Settings flow and process isolation described below.

## When to deliver

One successful transcription run produces one event for the saved meeting ID. Queueing,
progress, idle transitions and the final worker callback are all too early. The app must first
commit a nonempty transcript, speaker labels, language, duration and status to the store.
Only that successful commit in the transcription path offers an event to a nonblocking
receiver. The job then proceeds to optional voice matching and any separately requested
summary or naming work. No delivery acknowledgement is required to continue.

| Operation | Events |
| --- | --- |
| First successful transcript | One, after the saved document is readable |
| Successful re-transcription | One with a fresh run ID, even if the words are unchanged |
| Split recording | One for each successfully transcribed part, using its own ID |
| Cancelled, silent or failed run, including a failed write | None, even when the previous transcript is restored |
| Progress, edits, speaker assignment, summary, naming or tagging | None |
| Delete, restore, relaunch, interrupted-job recovery or browsing | None |

The event identifies the successful run. A later query can see newer edits or find the
meeting gone. A future dispatcher should drop pending deliveries for deleted meetings.
Restoration must not replay old events. Do not infer an event from the persisted status.

## Proposed input

One UTF-8 JSON object on stdin, followed by EOF. The fields are intentionally limited.

~~~json
{
  "version": 1,
  "event": "transcript_ready",
  "meeting_id": "abc123",
  "run_id": "1EC19E7C-D00D-47CD-A211-E474669FD6D9"
}
~~~

The meeting ID is local to the library. The run ID is a new UUID per run. Their pair lets
a receiver deduplicate deliveries. No title, transcript, notes, contacts, links, prompts,
credentials, paths or environment details are included. A receiver cannot assume CLI access
is enabled. Turning the command interface on must never enable a hook.

## Required controls before execution

- **Consent and identity.** Only the Settings UI may select, test, enable or disable an
  executable. Show its resolved location, signing identity, fixed arguments, the exact fields
  sent and the app privileges it could inherit. Testing uses a clearly marked synthetic event
  after the user approves. Require separate opt-in for real events. No CLI, socket, settings
  key, MCP method, import or restored meeting may configure, test or execute a hook.
- **Configuration integrity.** Keep approval outside the meeting database and exported settings.
  Store an app-bound approval record for the selected file identity, signing requirement or
  reviewed file digest, and fixed argument list. Protect the approval record with the app's
  access-controlled credential store. Verify the target again at launch and before each run.
  Reject substitution, symlinks, unexpected ownership or writable ancestors, stale approvals and
  unverified paths. Revoke on change or disable. Resolve the open-file versus execution race
  before shipping. A database field alone cannot authorize code execution.
- **Process boundary.** Launch the approved executable directly with a fixed argument vector.
  Never evaluate shell text or substitute meeting data into arguments. Use a private working
  directory, a minimal environment, closed inherited descriptors and no inherited provider
  credentials. Review which app permissions a child can use and whether a restricted helper is
  required. A child may still access local files or send data externally.
- **Backpressure and recursion.** Use a bounded in-memory queue, a single consumer and at most
  one attempt per event. Never wait on the receiver from the store, UI or transcription queue.
  Drop overflow with a visible count. No persistent replay or automatic retries. Suppress
  reentrant work from a hook while it runs, rate-limit repeated events per meeting and globally,
  and pause on a loop. A receiver can ask another process to trigger a new run, so a run ID
  alone cannot prevent recursion. Require a user action to resume a paused hook.
- **Timeouts and errors.** Close stdin after the record, discard both output streams, enforce a
  short wall-clock deadline and terminate the process group on timeout, disable or shutdown.
  Report last delivery time, failure category, exit status and dropped count in Settings, without
  child output or meeting content. Never mark a saved transcript as failed because delivery failed.
  An app crash may lose an undelivered event. Do not promise exactly-once external side effects.

## Verification

The [app-model check](../scripts/check-transcript-ready.swift) runs against a synthetic store.
It deliberately stalls a [fixed receiver](../scripts/tests/fixtures/transcript_receiver.py),
continues a re-transcription and two part saves, and makes the receiver write more than a pipe
buffer and exit unsuccessfully. It checks the exact event keys and IDs, restoration, recovery,
progress, cancelled work, a failed worker, a rejected SQLite commit and later summary edits.
No user-selected program runs. This exercise verifies event timing and isolation. Approval
storage, process-group termination and the Settings UX remain requirements for any future
execution feature.
