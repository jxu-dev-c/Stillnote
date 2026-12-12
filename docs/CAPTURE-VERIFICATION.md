# Capture verification matrix

This document defines the manual hardware verification matrix and automated checks for Stillnote's system audio and microphone capture across macOS audio output devices.

## Architecture summary

- **Microphone capture** runs through `AVCaptureSession` (`AVCaptureAudioDataOutput`) on `CaptureSession`'s serial callback queue, keeping headset and Bluetooth microphone activation decoupled from `ScreenCaptureKit`.
- **Automatic headphone system audio** inspects Core Audio output device metadata (`CaptureDeviceCatalog.defaultOutputDevice().isHeadphones`) so even when **Include system audio** is left off (the default for **New Meeting**, the menu bar, meeting reminders, and **⌘R**), system audio is automatically engaged whenever the active output is wired, USB, or Bluetooth headphones—both at start and on mid-recording headphone plug-in—and disengaged when returning to built-in speakers.
- **System audio capture** runs through `ScreenCaptureKit` (`SCStream`) configured with `captureMicrophone = false`, `capturesAudio = true`, `sampleRate = 48000`, `channelCount = 2` (native stereo), and `excludesCurrentProcessAudio = true`.
- **Route-change recovery** observes Core Audio's `kAudioHardwarePropertyDefaultOutputDevice`, `kAudioDevicePropertyDataSource`, `kAudioDevicePropertyNominalSampleRate`, and `kAudioDevicePropertyStreamConfiguration` properties, debouncing rapid Bluetooth A2DP/HFP switches before engaging, stopping, or rebuilding `SCStream`.
- **Normalization and timeline alignment** map both streams onto the shared host-clock `CaptureTimeline` via `CaptureTimestampMapper` and normalize mono, stereo, and discrete multichannel formats (across 16–48 kHz transitions) to mono 48 kHz WAVs in `PCMWriter`.
- **Silence detection** monitors system audio independently during capture (`SystemAudioHealthTracker`) and again while mixing (`AudioMixer.mixWithReport`). If system audio yields silence, the microphone recording is preserved as `.ready` with a nonfatal `capture_warning` that survives transcription and splitting.

## Automated coverage

Run `./scripts/check.sh` to execute the automated regression suite, including:

- `CaptureSupportTests`:
  - `PCMWriterTests`: mono/stereo (left-only, right-only, balanced), 4-channel discrete downmix, and mid-stream rate/channel transitions (48 kHz stereo -> 16 kHz mono -> 48 kHz stereo -> 44.1 kHz stereo).
  - `CaptureTimestampMapperTests`: host-aligned timestamps, pre-resume rejection, and zero-based/non-host clock anchoring.
  - `SystemAudioHealthTrackerTests`: disabled mode, grace period, missing buffers vs. silent buffers, and recovery when low-volume speech arrives.
  - `AudioMixerTests`: missing, empty (header-only), zero-filled, low-volume, and audible `system.wav` classification.
- `RecordingRecoveryTests`:
  - Nonfatal `capture_warning` creation when `system_audio` is enabled and `system.wav` is empty or silent (including recovered sessions).
  - No warning when `system_audio` is disabled (microphone-only control) or when `system.wav` has audible audio.
  - Persistence of `capture_warning` across SQLite round-trips, clearing `error` during transcription, and `RecordingSplit`.

## Manual device verification matrix

Use synthetic speech from another process (never private meeting audio), for example:

```sh
say -v Samantha "Remote participant test one two three four five."
```

Before each row:
1. Select the target output and input devices in **System Settings → Sound**.
2. Open Stillnote, press **⌘R** (New Recording), enable **Include system audio**, select the target microphone, and click **Start Recording**.
3. Speak locally into the microphone while running the `say` command from Terminal.
4. Stop and save the recording, then verify:
   - Live recording view stays clear of the "No system audio" warning once playback starts.
   - Saved audio playback contains both the local microphone voice and the remote synthetic speech.
   - Saved meeting has no capture warning banner.
   - Transcription includes the remote synthetic speech with distinct speaker attribution.

| Output device | Microphone | Screen video | Expected result |
| --- | --- | --- | --- |
| Built-in speakers | Built-in microphone | Off / On | Both tracks captured; no warning; remote speech transcribed. |
| Wired headphones (3.5 mm) | Built-in microphone | Off / On | Remote playback captured on `system.wav`; no warning. |
| Wired headset (3.5 mm) | Headset microphone | Off / On | Remote playback and headset mic both captured; no warning. |
| USB headphones / DAC | Built-in microphone | Off / On | Remote playback captured cleanly (including multichannel/stereo downmix); no warning. |
| USB headset | USB headset microphone | Off / On | Both tracks captured; no warning. |
| Bluetooth headphones / AirPods | Built-in microphone | Off / On | AirPods stay on A2DP stereo; remote playback captured; no warning. |
| Bluetooth headphones / AirPods | Headset / AirPods microphone | Off / On | HFP/A2DP transition handled without silent system track; both tracks captured. |
| Mid-recording switch (Speakers ↔ Headphones / AirPods) | Built-in microphone | Off / On | Output route monitor rebinds `SCStream`; playback resumes in saved audio. |
| Pause / resume with headphones | Built-in / headset microphone | Off / On | Timeline removes pause; audio stays aligned after resume. |
| Silence-warning check (System audio ON, no playback) | Built-in microphone | Off | Live warning appears after 10 s; saved meeting preserves mic audio, shows dismissible warning banner, and transcribes normally without clearing the warning. |
| Microphone-only control (System audio OFF) | Built-in / headset microphone | Off | No live or post-save system audio warning is shown. |
