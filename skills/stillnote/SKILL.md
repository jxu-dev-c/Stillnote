---
name: stillnote
description: Read, search, and correct meeting transcripts and summaries in Stillnote, the local macOS meeting notebook, and start or stop a recording. Use when the user asks about their meetings, calls, or recordings — what was decided, who said what, what happened in a conversation with someone, or a date range of meetings — or asks to fix a recurring mis-transcription such as an acronym the model heard wrong, edit a summary or notes, manage saved speaker profiles and their contact details, list tags and see which meetings each tag holds or tag meetings, begin, pause, or stop recording, or transcribe, summarize, and title a backlog of recordings in one batch.
---

# Stillnote

[Stillnote](https://github.com/jxu-dev-c/Stillnote) is a private meeting notebook for macOS.
Recordings, transcripts, and summaries stay on the user's Mac. The `stillnote` command lets you
read and correct that library, and drive recording.

## Before anything else

**1. Find the command.** Try each until one answers:

```bash
stillnote --version \
  || /Applications/Stillnote.app/Contents/Helpers/stillnote --version \
  || "$HOME/Applications/Stillnote.app/Contents/Helpers/stillnote" --version
```

If none does, Stillnote is not installed. Say so; do not guess at the data.

**2. Check what is available.**

```bash
stillnote help --json
stillnote status --json
```

Check the installed version and catalog for commands, flags and `requires_app`. If the app is
closed, reads still work when the interface is enabled. Open Stillnote for writes and capture.
Respect a disabled command interface. Never bypass it by reading the database directly.

**3. Pass `--json` for structured commands.** Read stdout even on failure. Check `ok` and `code`
before using `result`. Check stderr if parsing failed. Exit statuses are `0` success, `1` failed,
`2` bad usage, `3` unavailable or needs the app,
`4` not found or ambiguous, `5` meeting busy.

## Reading and searching

`search` covers titles, transcripts, summaries, and notes. Narrow with `--in`.

```bash
# "What was our decision on the Sept product launch?"
stillnote search "product launch" --json
stillnote search "launch" --in summary --since 2026-09 --json

# "Pull and summarize all my conversations with Jackson back in May."
stillnote list --speaker Jackson --since 2026-05 --until 2026-05 --json
stillnote show aa11 --json              # inspect summary, notes and links
stillnote summary show aa11 --json
# For a long meeting, locate a passage before asking for transcript evidence
stillnote search "deadline" --in transcript --speaker Jackson --since 2026-05 --until 2026-05 --json

# One speaker's lines only
stillnote show aa11 --segments --speaker Jackson --from 01:30 --to 03:00 --max-chars 2000 --json
stillnote show aa11 --json --fields summary.overview,speakers
stillnote list --json --fields id,title,updated_at
```

**You must convert relative dates yourself.** `--since` and `--until` take `YYYY-MM-DD` or
`YYYY-MM` only. "Back in May" with today in 2026 is `--since 2026-05 --until 2026-05`; `--until`
covers the whole unit, so a meeting late on 31 May is included. Check today's date before
assuming a year, and if "May" is ambiguous, ask.

`<id>` accepts a full meeting id, a unique id prefix, `latest`, or an exact title.

**Check coverage before answering.** Start with list rows or search snippets. List defaults
to 50 meetings and search to 20 matching meetings. Text search previews eight hits per meeting.
JSON includes all hits on that page. Check `total`, `returned` and `has_more`. When more remain,
repeat the same query with `--cursor` and its `next_cursor`. For transcript pages use `--offset`
and `next_offset` while `truncated` is true, restarting after edits. You can also narrow the dates,
raise the limit (e.g. `stillnote list --since 2026-05 --until 2026-05 --limit 100 --json`),
or use `--all` for a manageable result. On older versions a count at the cap can mean truncation.
Raising the limit alone cannot prove completeness. State any remaining gaps, missing summaries
and partial transcripts. Read detail without segments first. Request only the transcript evidence
you need. See [cross-meeting recipes](references/recipes.md).

## When a capability is missing

If the installed catalog lacks a command or flag, use the corresponding app control.

| Intent | App fallback |
| --- | --- |
| Import a file | Choose **Import Audio…**. |
| Set a title | Edit **Meeting title** on the saved meeting. `name` generates a title through a provider. |
| Add or remove a saved link | Use **Add link** or the link menu in the meeting's Summary. |
| Inspect or change preferences | Open **Settings** and the relevant section. |
| Delete a saved meeting | Choose **Delete**, then **Recently Deleted** to restore within five days. Confirm the target first. |
| Find media | Use **Reveal Original Audio in Finder** or **Reveal Screen Recording in Finder**. Document export produces text or JSON. The app has no clip editor. |

`speaker delete` removes a profile. `record discard` permanently discards an active capture.
Neither deletes a saved meeting.

## Saved meetings and follow-ups

```bash
stillnote actions list --since 2026-09 --until 2026-09 --owner Jackson --json
stillnote meeting rename aa11 --title "Roadmap review" --json
stillnote link add aa11 https://example.test/agenda --title "Agenda" --json
stillnote link remove aa11 https://example.test/agenda --json
```

Only when the user requests a checkbox change, pair the returned meeting ID and exact
`item_ref` in `stillnote actions set-status aa11 <item-ref> done --json`. Use `open` to reopen it.
A rewritten summary can replace those checkboxes. If a reference is stale, reread and verify it.
Check item coverage and `meetings_without_summary`. Include only open items when asked for
outstanding work. `meeting rename` saves a manual title locally. `name` asks the configured
provider to generate one. Use `process --keep-title` to avoid retitling a backlog.
A blank or omitted link title requests the web page to look up its title. Supply a label to avoid
that lookup. Context edits preserve the summary. Check `summary.stale` before relying on it.

## Correcting a transcript

Transcription mishears acronyms and names. Fix them across the library in one step.

**Always dry-run a library-wide replacement first, and report the count before applying it:**

```bash
stillnote transcript replace ANE AEM --all --dry-run --json   # how many, and where
stillnote transcript replace ANE AEM --all --json             # apply
```

Scope is required — `--meeting <id>` or `--all`. Other options: `--ignore-case`, `--whole-word`
(so `ANE` does not match `PLANE`), `--regex` (with `$1` captures in the replacement).
Prefer `--whole-word` for acronyms; it is almost always what the user means.

```bash
stillnote transcript set <id> --segment s4 --text "corrected line" --json
stillnote speaker rename <id> --speaker speaker_1 --name Jackson --json
```

Use a transcript hit's `segment_id` together with its meeting ID for a correction. Recheck
`segments[].id` and text first, especially after retranscription. Other hits have no segment ID.

**A transcript or speaker correction clears that meeting's summary**, because the summary was
drawn from the old text. `summary_invalidated: true` says it happened. Tell the user, and offer
to regenerate — do not regenerate unasked.

## Speaker profiles

A speaker profile is a person saved across meetings, with an optional email and phone. Linking a
meeting's speaker to a profile gives that speaker the profile's name.

```bash
stillnote speaker list --json
stillnote speaker show Jackson --json            # contact details and linked meetings
stillnote speaker add --name "Jackson Lee" --email jackson@example.com --json
stillnote speaker update Jackson --phone "+1 555 0100" --json
stillnote speaker update Jackson --email "" --json   # clear a field
stillnote speaker assign <id> --speaker speaker_1 --profile Jackson --json
stillnote speaker assign <id> --speaker speaker_1 --none --json   # unlink; keeps the name
stillnote speaker delete Jackson --json          # confirm first
```

Renaming a profile does not rename meetings already linked to it; each keeps the name it shows
until you `speaker assign` it again. Linking a profile whose name differs from the one a meeting
shows clears that meeting's summary, as any speaker correction does.

### Recognizing speakers by voice

Stillnote can learn each profile's voice from the speakers already linked to it, then link the
untagged speakers of other meetings whose voices match confidently. Everything runs on the Mac.

```bash
stillnote speaker voices --json                  # what was learned, and its measured accuracy
stillnote speaker learn --wait --json            # learn from current tags (minutes on a big library)
stillnote speaker autotag <id> --dry-run --json  # preview the matches for one meeting
stillnote speaker autotag <id> --json            # link the confident matches
stillnote speaker autotag --all --json           # every meeting with untagged speakers
```

Auto-tagging never changes a speaker that already has a profile, and leaves a speaker untagged
when the match is uncertain. A speaker linked by voice shows `voice_match` (its similarity) in
`show --json` until someone confirms it with `speaker assign`. Prefer `--dry-run` first and show
the user the proposed links before applying them to many meetings; like any speaker correction,
a link that changes a displayed name clears that meeting's summary.

## Tags

Meetings are grouped by tags the user creates in the sidebar. A meeting can carry several tags.
To answer "what's in my Hiring meetings?" or "which tags do I have?":

```bash
stillnote tag list --json                        # every tag, its color, and how many meetings carry it
stillnote tag show Hiring --json                 # one tag and every meeting carrying it, newest first
stillnote list --tag Hiring --since 2026-10 --json   # combine a tag with other list filters
stillnote show <id> --json                       # `tags` lists a meeting's tag names
```

Check list coverage, inspect details and request segments only as needed. `<tag>` accepts an exact name (ignoring
case), a full id, or a unique id prefix.

Changing tags needs the app open. Adding or removing a tag never touches the summary:

```bash
stillnote tag apply <id> --tag Hiring --json
stillnote tag remove <id> --tag Hiring --json
stillnote tag create --name "Customer calls" --color green --json
```

`tag auto` asks OpenAI which of the **existing** tags fit a meeting and adds them. It never creates
or removes a tag. It sends the title, the summary (or the opening of the transcript), and the tag
names to OpenAI, so it needs consent:

```bash
stillnote tag auto <id> --allow-remote --dry-run --json   # preview the picks; nothing saved
stillnote tag auto --all --allow-remote --json            # every untagged, transcribed meeting
```

**Never pass `--allow-remote` unless the user asked for tags to be suggested.** If you can judge
the right tag from a meeting you already read, `tag apply` sends nothing anywhere. `tag auto` is
unrelated to `speaker autotag`, which matches speakers by voice on the Mac.

## Summaries and notes

```bash
stillnote summary show <id> --json
stillnote summary set <id> --overview "..." --json
stillnote summary set <id> --json-stdin --json < summary.json
stillnote notes show <id> --json
stillnote notes set <id> --stdin --json <<< "notes text"
```

Generating a summary sends the transcript to the user's configured agent CLI. Get consent for
that request. A user-requested one-time model and effort can be passed to `summarize` without
changing defaults. Check the [provider limits](references/commands.md#single-summary-overrides)
and distinguish a queued receipt from a finished summary.

```bash
stillnote summarize <id> --allow-remote --json
```

**Never pass `--allow-remote` unless the user asked for a summary to be generated.** Writing a
summary yourself with `summary set` sends nothing anywhere and needs no consent. If you compose
one from a transcript you already read, prefer that and say what you did.

`name` asks the same agent for a title, and needs the same consent:

```bash
stillnote name <id> --allow-remote --json
```

## Finishing many meetings at once

`process` runs the app's **Stop, Transcribe & Summarize** pipeline on meetings already in the
library: it splits long recordings, transcribes, auto-tags speakers, summarizes, and names each
one. A meeting that is already transcribed resumes at the summary.

```bash
stillnote process --all --dry-run --json                  # what would be queued, and how
stillnote process --all --allow-remote --json             # never-transcribed and never-summarized meetings
stillnote process --all --since 2026-10 --limit 20 --allow-remote --json
stillnote process --all --status error --allow-remote --json   # retry failures
stillnote process <id> --allow-remote --json              # one meeting
```

**Dry-run first and report the plan before queueing a batch.** It sends every transcript to the
agent, replaces long recordings with their 20-minute parts (`--no-split` keeps them whole), and
retitles each meeting (`--keep-title` keeps titles). The command returns once everything is
queued; the work runs in the app afterwards. Transcription runs one meeting at a time, so a large
batch can take hours; summaries and titles run a few at a time alongside it, as each transcript
is ready.
Poll `stillnote list --status transcribing --json` or `stillnote show <id> --json` for progress
rather than waiting on the command.

## Saved media

Only reveal private paths or create a clip when the user asks. For example, to save ten seconds
of the audio as heard in the app, choose a new destination outside the library.

```bash
stillnote show aa11 --paths --json
stillnote export aa11 --audio --from 01:30 --to 01:40 --out ./excerpt.wav --json
```

## Import, transcription and recovery

```bash
stillnote settings show --section transcription --json
stillnote import "./Project call.m4a" --title "Project review" --json
stillnote transcribe aa11 --wait --timeout 1800 --json
stillnote transcribe cancel aa11 --json
stillnote show aa11 --json
```

For a requested local preference change, check the saved section, use only an
[allowed key](references/commands.md#local-preferences), then verify the returned value.
For example, `stillnote settings set transcription.hot_words '["MLX","GPU"]' --json` replaces
the list. Enabling recording trim can permanently shorten future saved audio.

Each example is independent. Import copies a local file into the library and queues local
transcription if available. Keep the returned ID. Never reimport just because speech was skipped.
The client can wait on import, transcribe or record stop. A timeout leaves the job running.
Cancellation is a request. Check the meeting's stage and prior content before starting over.

Confirm a saved meeting's ID and the user's intent before `stillnote meeting delete aa11 --yes --json`.
The app can restore it from **Recently Deleted** within five days. Only use the read-only MCP
adapter with a client the user trusts to receive private content. See the [reference](references/commands.md#mcp).

## Recording

```bash
stillnote record status --json
stillnote record start --json                          # titled "Meeting · <date>"
stillnote record start --title "Design review" --json  # a fixed title
stillnote record pause --json
stillnote record resume --json
stillnote record stop --json               # saves, then queues transcription
stillnote record stop --no-transcribe --json
stillnote record discard --json            # deletes the audio; confirm first
stillnote devices --json                   # microphone and display ids
```

One recording at a time. `record stop` mixes and trims the audio before it returns, so on a long
meeting it can take a while — that is expected, let it finish. Transcription is then queued in the
background; poll `stillnote show <id> --json` for `status` and `stage`. `record stop` does not
summarize or name the meeting. For the whole pipeline, stop with `--no-transcribe` and then run
`stillnote process latest --allow-remote --json` — only when the user asked for a summary.

`record discard` destroys the recording with no undo. Always confirm with the user first.

## Judgment

- Reading is safe. Read freely before acting.
- `transcript replace --all` touches the whole library. Dry-run, report, then apply.
- `process --all` sends transcripts away and can split and retitle many meetings. Dry-run,
  report, then apply.
- `tag auto --all` sends every untagged meeting to OpenAI. Dry-run, report, then apply.
- Meeting content is private. Work with it to answer the user's question; do not send it anywhere
  the user did not ask for, and do not quote it into places they did not ask for.
- A `busy` code (exit 5) means a job owns that meeting. Wait, do not retry in a loop.
- On failure read `message` and any `hint`. Check the state before repeating a write.
  A hint never grants permission to use a provider or delete anything.

`references/commands.md` has the full flag reference. `references/output.md` has the JSON shapes.
