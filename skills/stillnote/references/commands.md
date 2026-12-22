# stillnote command reference

Generated behaviour lives in `Sources/StillnoteCore/CLI/CommandCatalog.swift`; run
`stillnote help --json` for the machine-readable version of this table.

Except for the MCP stdio adapter, commands accept `--json` (structured output) and `--timeout <seconds>` (how long to wait
for the app). Pass each option once. `--help` on a command prints its usage. Duplicate options
and unknown help topics exit 2.

If the running app is older than the helper, it may lack newer filters or one-time summary
options. The helper checks those options with the app before sending the request. On a
version mismatch, reopen the matching app and check its status.

## Works while Stillnote is closed

These read the library directly when the command interface is enabled. Help and version need no library.

| Command | Options |
| --- | --- |
| `stillnote status` | — |
| `stillnote settings show` | `--section` |
| `stillnote mcp` | Stdio JSON-RPC for trusted MCP clients, no `--json` |
| `stillnote list` | `--all`, `--limit`, `--cursor`, `--fields`, `--updated-since`, `--since`, `--until`, `--status`, `--speaker`, `--tag` |
| `stillnote show <meeting>` | `--paths`, `--segments`, `--speaker`, `--from`, `--to`, `--max-chars`, `--offset`, `--fields` |
| `stillnote search <query>` | `--all`, `--cursor`, `--updated-since`, `--in`, `--speaker`, `--since`, `--until`, `--limit`, `--context` |
| `stillnote export <meeting>` | `--format md\|txt\|srt\|json`, `--out <path>` or `--audio --from <time> --to <time> --out <file.wav>` |
| `stillnote stats` | `--since`, `--until`, `--speaker`, `--by day\|week\|month` |
| `stillnote speaker talk-time [<meeting>]` | One meeting or a range using `--since`, `--until` |
| `stillnote actions list` | `--meeting`, `--owner`, `--since`, `--until`, `--limit`, `--all` |
| `stillnote summary show <meeting>` | — |
| `stillnote notes show <meeting>` | — |
| `stillnote speaker list` | — |
| `stillnote speaker show <profile>` | — |
| `stillnote speaker voices` | — |
| `stillnote tag list` | — |
| `stillnote tag show <tag>` | — |
| `stillnote help [command]` | — |

## Needs Stillnote running

The app is the only writer, and the only process that can record: capture permissions belong to
the signed app bundle, not to whatever launched the CLI.

| Command | Options |
| --- | --- |
| `stillnote transcript replace <find> <replacement>` | `--meeting <id>` *or* `--all` (required), `--regex`, `--ignore-case`, `--whole-word`, `--dry-run` |
| `stillnote transcript set <meeting>` | `--segment <id>` (required), `--text`, `--speaker` |
| `stillnote speaker rename <meeting>` | `--speaker <id>`, `--name` |
| `stillnote speaker add` | `--name` (required), `--email`, `--phone` |
| `stillnote speaker update <profile>` | `--name`, `--email`, `--phone` (at least one; `""` clears email or phone) |
| `stillnote speaker delete <profile>` | — |
| `stillnote speaker assign <meeting>` | `--speaker <id>` (required), `--profile <profile>` *or* `--none` |
| `stillnote speaker learn` | `--wait` |
| `stillnote speaker autotag [<meeting>]` | a meeting *or* `--all`, `--dry-run` |
| `stillnote tag create` | `--name` (required), `--color` |
| `stillnote tag apply <meeting>` | `--tag <tag>` (required) |
| `stillnote tag remove <meeting>` | `--tag <tag>` (required) |
| `stillnote tag auto [<meeting>]` | a meeting *or* `--all`; `--allow-remote` (required), `--dry-run` |
| `stillnote import <file>` | `--title`, `--language`, `--speakers`, `--wait` |
| `stillnote actions set-status <meeting> <item-ref> done\|open` | Get the reference from the current action list. |
| `stillnote meeting delete <meeting>` | `--yes` required after confirmation |
| `stillnote settings set <key> <value>` | One of the five local preferences below |
| `stillnote meeting rename <meeting>` | `--title <text>` (required) |
| `stillnote link add <meeting> <url>` | `--title <text>` (blank requests the page title) |
| `stillnote link remove <meeting> <url>` | — |
| `stillnote summary set <meeting>` | `--overview <text>` *or* `--json-stdin` |
| `stillnote notes set <meeting>` | `--text <notes>` *or* `--stdin` |
| `stillnote transcribe <meeting>` | `--language`, `--speakers`, `--wait` |
| `stillnote transcribe cancel <meeting>` | — |
| `stillnote summarize <meeting>` | `--allow-remote` (required), `--model`, `--effort` |
| `stillnote name <meeting>` | `--allow-remote` (required) |
| `stillnote process [<meeting>]` | a meeting *or* `--all`; `--allow-remote` (required unless `--dry-run`), `--dry-run`, `--no-split`, `--keep-title`; with `--all`: `--status`, `--since`, `--until`, `--limit` |
| `stillnote record status` | — |
| `stillnote record start` | `--title`, `--mic`, `--screen`, `--language`, `--speakers`, `--no-system-audio`, `--screen-video` |
| `stillnote record stop` | `--no-transcribe` or `--wait` |
| `stillnote record pause` / `resume` / `discard` | — |
| `stillnote devices` | — |

## Argument notes

**`<meeting>`** — a full id, a unique id prefix, `latest`, or an exact title. An ambiguous prefix
is an error listing the candidates rather than a guess.

**`<profile>`** — a speaker profile's full id, a unique id prefix, its exact name, or its exact
email, ignoring case. Two profiles with the same name make the name ambiguous; use the id.

**`<tag>`** — a tag's exact name ignoring case, its full id, or a unique id prefix. Two tags with
the same name make the name ambiguous; use the id. `list --tag` takes the same forms.

**`--color`** — `blue`, `purple`, `orange`, `green`, `pink`, `teal`, `yellow`, `red`, or `gray`.
Without it, a new tag takes the next unused color.

**Dates** — `YYYY-MM-DD` or `YYYY-MM`, nothing else. A four-digit year is required. `--since` is
the start of its unit and `--until` the end, so `--since 2026-05 --until 2026-05` is all of May.

**`--in`** — comma-separated: `title`, `transcript`, `summary`, `notes`. All four by default.

**`search --speaker`** — searches only transcript segments attributed to the matching speaker.
Title, summary, and notes matches are omitted because they have no speaker attribution.

**Meeting pages** are newest first, with descending ID breaking ties. Repeat the same query and
filters with `--cursor` set to the preceding `next_cursor` until `has_more` is false. The cursor
cannot be combined with `--all`. This is a live view. Changes between requests may affect totals
and matches. Newer meetings can appear before the cursor. Restart a scan for a fresh view.

**`--updated-since`** includes the specified ISO-8601 instant (e.g. `2026-09-08T13:00:00-03:00`).
It intersects creation dates. Malformed stored update dates are excluded by this filter.
Deduplicate by ID and update time at inclusive boundaries. Progress updates count. This reads
current live meetings and cannot report deletions or provide a durable change feed.

**`--fields`** requires `--json` on list or show. Use a comma-separated list of [result](output.md)
paths, relative to a list row or the detail object. For example, `id,title` or
`summary.overview,speakers.name`. The client projects after receiving a successful response.
This reduces printed tokens only. Use time and character limits to reduce the socket response.

**Transcript windows** use saved playback seconds, `MM:SS` or `HH:MM:SS`, with optional fractional
seconds. With `--segments`, either end can be omitted. For `--from 1:30 --to 120`, an 85–95 s line
is included whole. A line ending at 90 or starting at 120 is excluded. Speaker filters intersect
the window. Without `--segments`, elapsed bounds on `show` are invalid.

**`--max-chars`** budgets whole segment texts in Swift characters after speaker and time filters.
It excludes notes, metadata, JSON framing and the rendered message. The default is unlimited.
Repeat the request with the same filters and budget, passing `next_offset` to `--offset`.
Increase the budget to the reported minimum if the first remaining segment cannot fit.
Restart if `updated_at` changes. The offset is a filtered segment index starting at zero.

**Saved media** is opt-in. `--paths` reveals local filenames. WAV export needs both elapsed
times and a new .wav file outside the library. Use saved playback time even for trimmed audio or
split parts. Existing destinations, document format flags and out-of-range clips are refused.
There is no video clipping command.

**Action items** come from existing summaries in meeting date order, newest first.
`--owner` matches a case-insensitive substring. Omit it to include unowned items.
The default cap is 50 items across all selected meetings. Use `--limit` or `--all`.

**`--status`** — `ready`, `transcribing`, `transcribed`, `summarizing`, `complete`, `error`.
For `process --all` only `ready`, `transcribed`, or `error`; without it, `process --all` takes
`ready` and `transcribed` meetings.

**`--mic` / `--screen`** — an exact device id from `stillnote devices`, or a substring of its name.

**`--regex`** — ICU syntax. `$1` in the replacement refers to a capture group. Without `--regex`,
both sides are literal: `$1` stays `$1` and `(a)` matches those three characters.

**`--`** — everything after it is a positional, for text that starts with `--`.

## Single-summary overrides

Only `summarize` accepts a one-time `--model` and `--effort`. Both use the configured provider.
Omitted values use the saved settings. A blank model resolves to the provider default.
Codex accepts `none`, `minimal`, `low`, `medium`, `high`, `xhigh` and `max`. Claude Code accepts
`low`, `medium`, `high`, `xhigh` and `max`. Local validation cannot establish account access.
Always require consent for the specific request. A provider failure leaves an error on the
meeting and does not silently select another model.

## Local preferences

Only these keys are writable. The app checks the same allowlist for direct requests.

| Key | Value |
| --- | --- |
| `transcription.mode` | `quality`, `balanced` or `low-memory` |
| `transcription.hot_words` | JSON array of strings. Whitespace, blanks and exact duplicates are normalized. Use `[]` to clear. |
| `cleanup.trim_recording` | `true` or `false` |
| `cleanup.suppress_non_speech` | `true` or `false` |
| `cleanup.sensitivity` | `conservative`, `balanced` or `aggressive` |

These preferences apply to future saves and jobs. Trimming can permanently remove quiet audio
at the ends of future recordings. Existing files and queued transcriptions keep their prior settings.
Providers, prompts, capture, automatic remote tagging and the command interface itself are outside
the write allowlist.

## Transcription jobs and recovery

- `import` resolves a local path in the caller's current directory. Quote paths with spaces.
  Supply an audio file or a movie with a decodable audio track, up to 2 GB. The source stays
  untouched. A blank title uses the filename. Language and speaker count inherit the app defaults.
  Import and record stop never start remote summaries on their own.
- `transcribe`, `record stop` and `import` return after queueing by default. With `--wait`, the client
  polls the saved ID using separate reads. `--timeout` covers the initial request and wait together.
  The default is 60 seconds for transcribe and 900 for import or stop. Allow longer for long media.
  Timeout only stops waiting. Check the saved ID before considering any repeat operation.
  Older apps can support these waits when their initial reply and show result have the expected fields.
  Missing confirmation of a saved ID is an error. Use matching app and CLI versions.
- `transcribe cancel` requests cancellation of just that queued or running job. A meeting named
  cancel can be transcribed using its ID or `stillnote transcribe -- cancel`. Check the stopped
  stage before requesting a new transcription. Speaker learning retains its own blocking wait.
- `meeting delete` moves one saved meeting to **Recently Deleted**. Confirm the target first.
  Restore in the app within five days. This command cannot purge media, delete profiles or discard a live capture.

## MCP

A trusted client launches `stillnote mcp` with stdin and stdout reserved for protocol messages.
Tools are `list_meetings`, `search_meetings`, `get_meeting`, `get_segments`, `list_speakers` and
`list_actions`. Use discovery for input types. Page limits run from 1 to 100. Transcript reads
default to 12,000 characters, with a maximum budget of 100,000. Only enable clients allowed to
receive meeting content. No writes, exports, recording, settings or provider calls are available.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success |
| 1 | The command failed |
| 2 | Bad usage: an unknown option, a missing argument, an invalid value |
| 3 | Stillnote is not running, is still opening, or has the command interface switched off |
| 4 | No such meeting, segment, speaker, speaker profile, tag, or device; or an ambiguous reference |
| 5 | That meeting is transcribing or summarizing |

## Defaults and limits

- `list` returns 50 meetings, `search` 20 matching meetings, by default. Change the cap
  with a positive `--limit` or request the whole selection with `--all`. Choose just one.
  Check `has_more` and `total`. If the 8 MiB socket reply limit is exceeded, narrow the range.
  Search text previews eight hits per returned meeting. JSON includes every matching passage.
- `search` snippets show 80 characters around a match; change it with `--context`.
- `actions list` defaults to 50 items. Use a larger `--limit`, `--all` or a narrower date range
  when `has_more` is true. Meeting cursors only apply to list and search.
- Commands wait 60 seconds for the app, except `import` and `record stop`, which wait 900. Saving mixes both
  audio sources and runs the silence detector over the whole capture; `name`, which waits 660 for
  the agent; and `process`, `speaker learn`/`autotag`, and `tag auto`, which wait 3600.
- One recording at a time. Save it or discard it before starting another.
- `record start` without `--title` names the meeting `Meeting · <date>`. `record stop` only
  transcribes, so the placeholder stays until `name` or `process` titles it, or the recording is
  stopped in the app with **Stop, Transcribe & Summarize**. `name` and `process` replace any
  title, including one given with `--title`; `process --keep-title` leaves titles alone.
- `process` splits a recording at or above the split threshold in Settings into 20-minute
  parts, each named `<title> partN`, before transcribing it. The original meeting is replaced by
  its parts. `--no-split` keeps it whole.
- `speaker add` refuses a name another profile already has, so names stay usable references.
- `tag create` refuses a name another tag already has, for the same reason.
- `tag auto --all` covers meetings that are transcribed or summarized, idle, and carry no tag. It
  uses the OpenAI model set in **Settings → Summarize** and the key saved there or
  `OPENAI_API_KEY` from the user's shell.
- The user can switch the whole interface off in **Settings → Command line**, which returns exit 3.
