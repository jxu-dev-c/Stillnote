# Privacy and removal

Recordings, transcripts, notes, speaker contacts, and summaries are stored locally under
`~/Library/Application Support/Stillnote/`. They are not encrypted by Stillnote; protect
the Mac account and backups accordingly. Deleting a meeting removes its database record
and associated media, but does not erase backups or guarantee forensic erasure.

The setup preview uses a fictional conversation. Granting access does not start a
recording. The speech model downloads only when you choose **Download**.

When you start a recording, Stillnote includes the microphone and system audio by default.
System audio can include calls, notifications and playback from other apps. To record only
the microphone, turn off **Include system audio by default** in **Settings → Record** or
uncheck **Include system audio** in **⌘R** for one meeting. The command line has its own
option, `stillnote record start --no-system-audio`. Screen video requires a separate opt-in.

Network activity includes dependency installation, public Hugging Face model downloads,
page-title and favicon requests for context links, optional summary CLI requests, and optional OpenAI requests for suggested tags.
Summaries send transcript text and speaker labels to the provider chosen in setup or
**Settings → Summarize**; recordings with screen video always include the local video path
as text. The agent can access that path according to its own configuration and permissions. **Name Meeting** sends the
meeting's summary, or the opening of its transcript and speaker labels when there is no summary.
Choosing a provider in setup or Settings is the consent: the window does not ask again for each request. Provider retention and
account policies apply. No cloud transcription fallback is used.

## Suggested tags (OpenAI)

**Suggest Tags**, **Auto-Tag Meetings…**, and `stillnote tag auto` send a meeting's title, its
summary (overview, key points, and decisions) or the opening of its transcript with speaker labels,
and the names of your tags to OpenAI's Decisions API. Nothing is sent until you
choose one of those, or turn on **Suggest tags after each summary** in **Settings → Summarize**,
which then tags each newly summarized meeting without asking again. The `stillnote` command needs
`--allow-remote` on every `tag auto`. OpenAI's API data policies apply.

The OpenAI API key saved in **Settings → Summarize** is stored in the macOS login Keychain, not in
Stillnote's database. Without one, Stillnote reads `OPENAI_API_KEY` from its environment or your
login shell. **Remove** deletes the saved key.

## Voice recognition

Learn Voices and Auto-Tag compute voiceprints: numbers that describe how each speaker in a
meeting sounds. They are computed on this Mac by the bundled worker and stored in the same
private database as the meetings, never sent to a summary provider, written to exports, or
printed by the `stillnote` command, which reports only counts and accuracy. The first run
downloads a public 15 MB voice model from Hugging Face, which sends no audio. Deleting a meeting
retains its voiceprints in Recently Deleted for five days; **Forget Voices** in Settings → Speakers deletes all of them, including archived voiceprints. Profile
links made by voice are ordinary speaker tags and stay until changed.

## Meeting reminders

Meeting reminders are off until turned on in setup or **Settings → Record**. While they are on,
Stillnote asks Core Audio which processes are capturing from an input device. It reads only their
bundle identifiers and never their audio, needs no macOS permission, and saves nothing about what
it sees. Turning reminders off stops the observation entirely.

## The stillnote command

While Stillnote is open it accepts commands on a Unix domain socket at
`cli.sock` inside the data folder. That is a filesystem object, not a network port: its directory
is `0700` and the socket itself `0600`, so only this macOS user can connect, and nothing is
listening once the app quits. The socket itself stays on this Mac.

Anything running as this user — including an AI agent you point at the command — can therefore
read every meeting, correct transcripts and summaries, and start, stop, or discard a recording,
which means it can switch on the microphone. Turn the whole interface off in
**Settings → Command line** to refuse library access and controls. The bundled client checks
that setting even when no socket is listening, including for status. Help and version use no
library. Status can diagnose a missing library without creating one. This preference cannot
restrict other software running as your user from accessing files you own.
Generating a summary requires separate approval.
`stillnote summarize` requires an explicit `--allow-remote`, so an agent cannot send a transcript
to a provider CLI without consent on that command.

On a saved meeting, `link add` with an omitted or blank title makes the same best-effort HTTP(S)
request as the app editor. The site can see the requested URL and your network address. Supply
a title to avoid that lookup. Saving a link or a manual title does not contact a summary provider.

`show --paths` reveals the full local path and presence of each referenced media file. The path
may contain your username. WAV export writes a new owner-only file outside the library, using
a temporary private folder for decoding. The clip is a separate copy. Deleting the meeting
does not delete exported files.

Import reads a local file accessible to the app under the same macOS account and copies it
into the library. Movies are kept as audio sources. Importing does not ask a remote provider
to summarize. The saved ID remains available even when local speech is unavailable.
`settings show` returns selected persisted options, including hot words, without prompts, keys
or environment variables. Treat personalized vocabulary as private. Only transcription mode,
hot words and three local cleanup options are writable. Enabling trim can remove audio permanently
from the start or end of future saved recordings.

The optional `stillnote mcp` bridge uses the same opt-out and passes private results to the
client that launched it. That client can store or forward them to an external service. Choose
trusted clients and review their tool permissions. Discovery uses no meeting data. Each call
checks access again, even on an established connection. The tools have no interface for
commands, exports, file paths, settings, recording, edits, or provider calls. Speaker listings
omit contact fields. Meeting content can itself contain sensitive details. The bridge writes
only protocol messages to stdout and does not log meeting data.

A file named `cli.sock` may remain in the data folder after Stillnote quits. It carries no
content; the next launch reclaims it once a connection proves nothing is listening.

To uninstall, quit Stillnote, remove the app, and optionally remove its Application Support
folder to delete recordings and models (and any legacy Python runtime). Back up wanted recordings
first. Environment-variable overrides may place data elsewhere; remove those separately.
CLI accounts and their credentials belong to the independently installed provider CLIs.

## Recently Deleted

Deleted meetings, transcripts, notes, and recordings stay on this Mac for five days and can be restored from Recently Deleted above Settings. After 120 hours, Stillnote removes them permanently on its next cleanup (at launch and every minute while running). They are not moved to macOS Trash. Meetings deleted before this feature cannot be recovered through it.

## Proposed transcript-ready hook

The [transcript-ready design](TRANSCRIPT-READY.md) is disabled. Stillnote does not launch
user code when it saves a transcript. The development test uses only a fixed local receiver and
synthetic meetings. A future opt-in executable could inherit the app's privileges, read files
or disclose private information over the network, even if its input contains only IDs. Any
such feature must require separate approval in Settings. Command access, MCP configuration
and imported data grant no such approval.
