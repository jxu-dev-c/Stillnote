# Stillnote

An extremely lightweight, private meeting notebook for your Mac. Record meetings or import recordings,
turn speech into speaker-labeled transcripts, and keep summaries and notes together.

Transcription and speaker detection are powered by [OpenMOSS's MOSS-Transcribe-Diarize model](https://huggingface.co/OpenMOSS-Team/MOSS-Transcribe-Diarize).

<img width="1268" height="895" alt="image" src="https://github.com/user-attachments/assets/1dc6f398-8ca3-46db-832e-b40ef7d594d3" />

<img width="752" height="620" alt="image" src="https://github.com/user-attachments/assets/3b5631d6-6acf-43a9-9374-9ea429d1325c" />


## Why Stillnote?

- **Local transcription.** Transcription and Speaker Detection entirely stay on your Mac.
- **AI Agent summaries.** Use **Codex or Claude Code CLI** for summaries, without needing extra API configurations. 
- **Stop how you like.** End a recording with **Stop Recording** to just save it, or with
  **Stop, Transcribe & Summarize** to have it split if it's long, transcribed, summarized, and
  named without another click, from the recording page or the menu bar.
- **Read meetings like lyrics.** The transcript follows playback line by line, and the summary
  keeps decisions, action items, links, and notes on one page. Swipe meetings in the list to star
  or delete them. Recently Deleted, above Settings, keeps deleted meetings and recordings recoverable for five days.
- **Calendar view.** Choose Calendar in the sidebar for a Day, Week, or Month calendar with each
  meeting at the time it was recorded, in its first tag's color.
- **Tags.** Give a meeting as many tags as fit, from its context menu, and browse each tag from the
  sidebar. **Suggest Tags** and **Auto-Tag Meetings** ask OpenAI’s Decisions API which of your tags fit, using an
  API key saved in Settings or `OPENAI_API_KEY`; nothing is sent unless you ask, or turn on
  tagging after each summary.
- **Recognize speakers by voice.** Tag speakers in a few meetings, then **Learn Voices** in
  **Settings → Speakers**. Stillnote checks itself against your own tags and reports how
  accurate it is, then **Auto-Tag Speakers** links the speakers of new meetings whose voices
  match a profile confidently, per meeting, for the whole library, or after every transcription
  if you turn that on. Voices never leave your Mac.
- **Meeting reminders (opt-in).** When Teams, Zoom, Google Meet, or another meeting app starts using the microphone, Stillnote can offer to start recording. Turn it on in **Settings → Record**.

## Installation

**Requirements:** Apple silicon Mac and macOS 15+. Install with [Homebrew](https://brew.sh) or the app ZIP.

```bash
brew install jxu-dev-c/stillnote/stillnote
```

The app bundles its native Swift speech engine. Python and a separate runtime
installation are not needed. This command requires
the first Homebrew-enabled release to have been published to the
[Stillnote tap](https://github.com/jxu-dev-c/homebrew-stillnote).

Open Stillnote from Applications. The app is signed with Stillnote's own certificate but not
Apple-notarized; if macOS blocks its first launch, use [Open Anyway in Privacy & Security](https://support.apple.com/en-gb/102445).
If that fails or the icon keeps bouncing, follow the self-signing steps below.

A new library opens a guided setup. Choose what to record, grant microphone and
screen/system audio access, and download the local speech model (about 1.3 GB).
For optional AI summaries, install and sign in to the Codex or Claude Code CLI.
You can skip setup, change individual choices in **Settings**, or run it again
from **Help → Set Up Stillnote…**. Existing libraries open as usual.

New meetings record your microphone and audio from other apps by default, including
remote voices on headphones and notification sounds. Change the default in **Settings → Record**
or press **⌘R** to choose microphone only for one recording. Screen video stays off by default.

New recordings are titled `Meeting · <date>`, and imports with a blank **Title** use their
filename. Click **Name Meeting** beside the title to have the summary provider suggest one from
the meeting's summary, or its transcript when there is no summary. **Stop, Transcribe &
Summarize** does this for you once the summary is ready. Summaries themselves never change titles.

Choose **Export → Copy Summary** to copy the overview, key takeaways, decisions, and next
steps (including owners and due dates), without the transcript or provider/model details.

## If the icon keeps bouncing or Open Anyway does not work

The current release is signed with Stillnote's own certificate, but it is **not Apple-notarized**.
On some Macs, macOS can hold it before startup even after **Open Anyway**. 

You can make a fresh copy and self-sign it locally. This does **not** require a paid
Apple Developer membership. Only do this with Stillnote downloaded from this project's
release or Homebrew tap: self-signing is your local approval, not an Apple malware check.

1. Quit Stillnote. If its icon keeps bouncing, use **Apple menu → Force Quit → Stillnote**.
2. Open **Terminal**, paste the entire block below, and press Return. It detects the
   usual app locations; for a custom install, set `source_app` to that app's full path.

```bash
(
  set -eu
  source_app="/Applications/Stillnote.app"
  if [ ! -d "$source_app" ]; then
    source_app="$HOME/Applications/Stillnote.app"
  fi
  if [ ! -d "$source_app" ]; then
    echo "Stillnote.app was not found. Set source_app to your installed app's path."
    exit 1
  fi

  # A new path matters: signing the already-stalled copy in place may not help.
  target_app="$HOME/Applications/Stillnote Local $(date +%Y%m%d-%H%M%S).app"
  if [ -e "$target_app" ]; then
    echo "The destination already exists. Wait a second and run this again."
    exit 1
  fi
  /usr/bin/codesign --verify --strict "$source_app"
  mkdir -p "$HOME/Applications"
  /usr/bin/ditto --noextattr --norsrc "$source_app" "$target_app"
  /usr/bin/codesign --force --sign - --options runtime --timestamp=none \
    --identifier local.stillnote.app "$target_app"
  /usr/bin/codesign --verify --strict "$target_app"
  /usr/bin/open "$target_app"
  echo "Open this copy from now on: $target_app"
)
```

The command copies the bundle without its downloaded-file metadata, applies a local
ad-hoc signature, and opens it at a new path. It does not change global Gatekeeper
settings or delete the original app, meetings, notes, or downloaded models.

3. Use the new **Stillnote Local …** app in your user Applications folder. Replace any
   Dock shortcut pointing to the old copy. This copy carries your local ad-hoc signature
   instead of Stillnote's certificate, so macOS asks for capture permissions again, and again
   each time you repeat these steps.

This is a workaround for affected Macs, not a notarized release or a guaranteed fix for
every launch failure. Homebrew continues to manage the original app; the local copy does
not update automatically. After a Homebrew upgrade, quit Stillnote and repeat the steps
using the updated original. If it still fails, report your macOS version and Terminal
output; do not disable Gatekeeper globally.

## Updates and repair

Microphone and screen/system audio permissions carry over between updates. Updating from
0.11.0 or earlier asks for them one last time, because those releases were ad-hoc signed. If
**Screen & System Audio Recording** shows Stillnote enabled but capture still fails, select
Stillnote there, remove it with **−**, and allow it again when Stillnote asks.

Quit Stillnote before updating:

```bash
brew update
brew upgrade --cask jxu-dev-c/stillnote/stillnote
```

To repair the bundled speech engine, run `brew reinstall --cask jxu-dev-c/stillnote/stillnote`
or replace the app using a fresh ZIP. Existing installations need a one-time download
of the converted 8-bit model in Settings. Existing meetings and old model files are preserved.

Uninstall with `brew uninstall --cask jxu-dev-c/stillnote/stillnote`. These preserve your meetings,
settings, and models. Avoid `--zap` or deleting Application Support to keep your data.

## Command line and AI agents

Stillnote bundles a `stillnote` command for reading and correcting meetings and for driving
recording. Homebrew puts it on your `PATH`; otherwise call it at
`/Applications/Stillnote.app/Contents/Helpers/stillnote`, or symlink it somewhere on your `PATH`.

```bash
stillnote status
stillnote list --speaker Jackson --since 2026-05 --until 2026-05
stillnote search "product launch" --in summary
stillnote show latest --segments --from 1:30 --to 3:00 --max-chars 2000
stillnote actions list --owner Jackson
stillnote stats --since 2026-05 --until 2026-05 --by week
stillnote speaker talk-time latest
stillnote settings show --section transcription
stillnote transcript replace ANE AEM --all --dry-run   # count first
stillnote transcript replace ANE AEM --all --whole-word
stillnote speaker list
stillnote speaker update Jackson --email jackson@example.com
stillnote speaker autotag latest --dry-run   # preview voice matches
stillnote record start          # titled "Meeting · <date>"; or --title "Design review"
stillnote record stop
stillnote process --all --dry-run   # what transcribe → summarize → name would queue
stillnote help
```

Read commands work with the app open or closed. Turn off **Settings → Command line** to disable
both paths. Changes and recording need the running app. Add `--json` for structured results.
List and search return 50 and 20 meetings by default. Follow `next_cursor` with `--cursor`
while `has_more` is true. The [command reference](skills/stillnote/references/commands.md)
covers importing local files, waiting for transcription, cancellation and five-day recovery.

Generating a summary sends the transcript to your configured agent CLI. The window uses the
provider chosen in Settings without asking again, but a command may come from an agent, so it
asks for consent explicitly: `stillnote summarize <id> --allow-remote`. The same goes for
`stillnote name`, which titles a meeting, and `stillnote process`, which runs **Stop, Transcribe &
Summarize** on meetings already in the library — one, or a whole backlog with `--all`.

### Read-only MCP clients

Configure a trusted MCP client to launch the bundled CLI over standard input and output.

```json
{
  "mcpServers": {
    "stillnote": {
      "command": "/Applications/Stillnote.app/Contents/Helpers/stillnote",
      "args": ["mcp"]
    }
  }
}
```

The six tools list and search meetings, read detail or selected transcript segments, list
speaker names and list existing action items. No network port is opened. The client receives
private content and may forward it to a model or service. Only enable clients you trust.
See the [privacy guide](docs/PRIVACY.md#the-stillnote-command).

### Agent skill

To let a coding agent use all of this, install the published skill with the
[skills CLI](https://github.com/vercel-labs/skills):

```bash
npx skills add jxu-dev-c/Stillnote
```

It teaches the agent the commands, the JSON shapes, and the care they call for — to count the
matches of a library-wide replacement before applying it, to tell you when a correction cleared a
summary, and never to send a transcript to a provider unless you asked. The source is in
[skills/stillnote](skills/stillnote/SKILL.md).

## Contributing

Bug reports, suggestions, and pull requests are welcome. Read the
[contributing guide](CONTRIBUTING.md), keep changes focused, and run
`./scripts/check.sh` before submitting a pull request. Use synthetic examples
instead of private meeting content.

### Transcription modes

Choose a mode in **Settings → Transcribe → Mode**. **Quality** is the default and
preserves the model's original context precision. **Balanced** compresses context
memory moderately. **Low Memory** compresses it further; recognition and speaker
labels can differ. Every mode uses the same installed model and keeps the whole
meeting in context. No additional downloads are required.

The choice is saved automatically and applies to jobs queued afterward, including
retranscriptions. If the selected mode cannot fit the Mac's memory budget, the job
stops and suggests a lower-memory mode or shorter recording. Existing transcripts
remain intact. Compression reduces context storage; it does not guarantee faster
transcription. See [performance verification](docs/TRANSCRIPTION-PERFORMANCE.md).

### Transcription hot words

In **Settings → Transcribe → Hot words**, type a word or phrase and press Return to
add it. Names, acronyms, and specialized terms guide MOSS recognition; they are hints,
not guaranteed replacements. One list is saved locally for your macOS user as you edit
it, and applies to all transcriptions and retranscriptions queued afterwards. Existing
transcripts are unchanged. To disable hints, clear the list. Duplicate entries are removed.

Hot words are supported by the bundled native speech engine.

### Split a long recording

Saved audio-only meetings of 50 minutes or longer show **Split Recording** in the
meeting header. Change the threshold (in steps of 5 minutes) in **Settings → Record →
After recording**. Screen recordings cannot be split. **Stop, Transcribe & Summarize** splits
a recording at or above the threshold right away, without the confirmation sheet, then
transcribes, summarizes, and names each part; named parts keep their `partN` suffix.

Review the confirmation sheet before choosing **Split and Replace Original**. This
replaces the original meeting and audio with 20-minute parts (plus any shorter final
part), named `Original title part1`, `Original title part2`, and so on. Each part keeps
its portion of the transcript with local timestamps, copies notes and context links,
and starts with an empty summary. Generate a new summary when ready. A sentence that
crosses a cut belongs to the part containing its midpoint; its words are not split.
