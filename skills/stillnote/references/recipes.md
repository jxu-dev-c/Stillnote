# Questions across meetings

Check the installed catalog with `stillnote help --json`. Use local creation dates. Report the
range, number examined, total matching and any gaps in the answer. Follow the
[coverage steps](../SKILL.md#reading-and-searching) for **every** list or search. If results are
capped, subdivide or label them partial. Flag missing summaries and incomplete transcripts.
Use actual IDs from each result in place of `aa11`. These recipes only read local data.

## Weekly follow-ups, 7–13 September 2026

```bash
stillnote list --since 2026-09-07 --until 2026-09-13 --json
stillnote actions list --since 2026-09-07 --until 2026-09-13 --json
stillnote summary show aa11 --json
stillnote search "draft" --in transcript --since 2026-09-07 --until 2026-09-13 --json
```

Check meeting and item coverage separately, including `meetings_without_summary`. If the actions
page has `has_more`, narrow the dates, raise `--limit` or use `--all` for a manageable selection.
Separate checked items from open ones. Missing completion means open. Verify each supporting passage. Return meeting ID,
passage, task, stated owner and stated due date. Leave missing details unspecified.
An unsummarized meeting can still contain follow-ups. Never generate a summary implicitly.

## Monthly hours, September 2026

```bash
stillnote stats --since 2026-09 --until 2026-09 --by month --json
# Fallback when stats is unavailable
stillnote list --since 2026-09 --until 2026-09 --limit 100 --json
```

Use uncapped stats and check `unknown_duration` before reporting full hours. A speaker filter
selects full meetings. Use `stillnote speaker talk-time --since 2026-09 --until 2026-09 --json`
for attributed speech instead. When using list rows, check `has_more` and deduplicate by
meeting ID across pages. Sum saved seconds once per meeting,
then divide by 3,600. Count missing or unknown durations separately. Segment counts say nothing
about time. For example, 450 and 900 seconds, a repeat of the first ID, and one unknown give
**22.5 known minutes and one meeting of unknown duration**.

## Decisions with a person, May 2026

```bash
stillnote list --speaker Jackson --since 2026-05 --until 2026-05 --json
stillnote show aa11 --json
stillnote search "adapter" --in transcript --since 2026-05 --until 2026-05 --json
```

Check list and search coverage separately. Confirm the person in each candidate meeting.
Use summary decisions to locate evidence. Check the transcript and quote the passage with
meeting ID and time before attributing a decision. Speaker-scoped search only finds that
speaker's words and can miss a decision someone else announced.

## Quarterly one-on-ones, July–September 2026

```bash
stillnote list --speaker Priya --since 2026-07 --until 2026-09 --json
stillnote show aa11 --json
stillnote show aa11 --segments --speaker Priya --max-chars 2000 --json
```

Check coverage before counting. Cross-check identity, context, participants and relevant speech.
A name match alone cannot establish attendance, task ownership or a one-on-one. Report
uncertain meetings separately with IDs and supporting evidence.

## Daily digest, 8 September 2026

```bash
stillnote list --since 2026-09-08 --until 2026-09-08 --json
stillnote show aa11 --json
```

Compare returned and total meetings. Group highlights, decisions and open actions under the
meeting IDs. Cite evidence from the saved content and identify missing or unfinished results.
Keep the digest local unless the user explicitly asks to share it.
