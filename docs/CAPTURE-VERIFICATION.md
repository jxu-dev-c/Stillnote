# Capture verification

Run `./scripts/check.sh` for capture configuration, stereo and multichannel mixing, format
changes, pause timing, intentional stops, saved warnings, and recovery. These tests use synthetic
data. They do not exercise a physical audio route or macOS capture permissions.

## Device checks

Use a test account with permission to record. Close unrelated apps that play sound. Leave
**Include system audio by default** enabled in **Settings → Record**. For each row, select
the input and output in macOS Sound settings. Start **New Meeting** without changing any
options. Repeat with **⌘R** and screen video enabled.

| Output | Microphone | Additional check |
| --- | --- | --- |
| Built-in speakers | Built-in | Confirm the system audio indicator responds independently of mic pickup. |
| Wired 3.5 mm headphones | Built-in and headset, if available | Listen for the remote voice with the speakers silent. |
| USB headset or DAC | Built-in and USB, if available | Check stereo playback on both channels. |
| Bluetooth headphones or AirPods | Built-in and headset | Start playback before opening the headset mic, then repeat after it opens. |
| Speakers → headphones → speakers | Built-in | Repeat the remote phrase after each change. |
| Meeting app routed to headphones while macOS uses speakers | Built-in | Use synthetic speech in a test call routed through the app. |

Speak a local phrase, then play a distinct remote phrase from another process, for example
`say -v Samantha "The engineering team finished the database changes on Friday."`
Pause and resume once. Confirm that the live silence notice clears during playback, both
voices are audible in the saved recording, paused audio is absent, and transcription includes
both phrases with distinct speaker labels. Record macOS version, devices and results for each row.

## Controls

- With headphones connected, uncheck **Include system audio** in **⌘R**. Confirm the
  microphone-only notice appears before starting. Repeat playback. Expect only the local voice
  and no system audio warning. The next quick recording should still include system audio.
- Switch the default off in **Settings → Record**. Relaunch and verify that **New Meeting**,
  the menu bar, meeting reminders, and **⌘R** start with microphone only, even after a route
  change. Verify the CLI separately using `stillnote record start --no-system-audio`.
- Enable system audio and speak locally with no playback for ten seconds. Verify a live notice,
  then play speech, wait another ten seconds in silence, and confirm the notice returns.
  Save a separate recording with no playback at all. Check that its microphone audio survives
  and its dismissible warning remains after transcription.
- Stop capture from the macOS recording controls. Verify Stillnote stops, lets you save,
  and never starts a replacement stream.
