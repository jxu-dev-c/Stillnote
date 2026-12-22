# Stillnote

A lightweight, private meeting notebook for your Mac. Record or import meetings, get
speaker-labeled transcripts, and keep summaries and notes together.

[![Stillnote in 30 seconds: recording, transcript, summary, search, and calendar](docs/media/stillnote-promo.webp)](docs/media/stillnote-promo.mp4)

## Features

- **Local transcription.** Speech and speaker detection run on your Mac with
  [MOSS-Transcribe-Diarize](https://huggingface.co/OpenMOSS-Team/MOSS-Transcribe-Diarize).
- **Summaries without API keys.** Use your existing Codex or Claude Code CLI. Summaries send the
  transcript to that provider.
- **One-click finish.** Stop a recording and have it transcribed, summarized, and named.
- **Speaker recognition.** Learn voices from meetings you've tagged and label them in new ones.
- **Easy to find.** Search, star, and tag meetings, or browse them on a calendar.
- **Meeting reminders.** Optionally get an offer to record when a meeting app uses the microphone.

## Install

Requires an Apple silicon Mac and macOS 15 or later.

```bash
brew install jxu-dev-c/stillnote/stillnote
```

Or download the ZIP from [Releases](https://github.com/jxu-dev-c/Stillnote/releases/latest).
On first launch, Stillnote guides you through permissions and the speech model download (about 1.3 GB).

Stillnote is not Apple-notarized. If macOS blocks it, use
[Open Anyway](https://support.apple.com/en-gb/102445). If it still won't open, see
[Troubleshooting](docs/TROUBLESHOOTING.md).

To update, quit Stillnote and run `brew update && brew upgrade --cask jxu-dev-c/stillnote/stillnote`.

## Agent skill

```bash
npx skills add jxu-dev-c/Stillnote
```

## Learn more

- [Using Stillnote](docs/USAGE.md): transcription modes, hot words, and splitting long recordings
- [Troubleshooting](docs/TROUBLESHOOTING.md): launch problems, permissions, repair, and uninstalling
- [Command line](skills/stillnote/references/commands.md)
- [Privacy](docs/PRIVACY.md)
- [Contributing](CONTRIBUTING.md)
