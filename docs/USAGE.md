# Using Stillnote

## Naming and export

New recordings are titled `Meeting · <date>`, and imports with a blank **Title** use their
filename. Click **Name Meeting** beside the title to have the summary provider suggest one from
the meeting's summary, or its transcript when there is no summary. **Stop, Transcribe &
Summarize** does this for you once the summary is ready. Summaries themselves never change titles.

Choose **Export → Copy Summary** to copy the overview, key takeaways, decisions, and next
steps (including owners and due dates), without the transcript or provider/model details.

## Transcription modes

Choose a mode in **Settings → Transcribe → Mode**. **Quality** is the default and
preserves the model's original context precision. **Balanced** compresses context
memory moderately. **Low Memory** compresses it further; recognition and speaker
labels can differ. Every mode uses the same installed model and keeps the whole
meeting in context. No additional downloads are required.

The choice is saved automatically and applies to jobs queued afterward, including
retranscriptions. If the selected mode cannot fit the Mac's memory budget, the job
stops and suggests a lower-memory mode or shorter recording. Existing transcripts
remain intact. Compression reduces context storage; it does not guarantee faster
transcription. See [performance verification](TRANSCRIPTION-PERFORMANCE.md).

## Transcription hot words

In **Settings → Transcribe → Hot words**, type a word or phrase and press Return to
add it. Names, acronyms, and specialized terms guide MOSS recognition; they are hints,
not guaranteed replacements. One list is saved locally for your macOS user as you edit
it, and applies to all transcriptions and retranscriptions queued afterwards. Existing
transcripts are unchanged. To disable hints, clear the list. Duplicate entries are removed.

Hot words are supported by the bundled native speech engine.

## Split a long recording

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
