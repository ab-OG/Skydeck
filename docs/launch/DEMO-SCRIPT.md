# Demo recording script

A 45-60 s recording of one real session, following the kit's demo plan. The actual recording needs a human voice and an interactive screen; this script makes it one take.

## Before recording

- Clean desktop: close mail, chats, notifications, personal windows. Use a sample document, not real data.
- Provider check: Settings → Models shows a working provider. Prefer the fastest working model for the take.
- Window size: the command bar at its default size, screen at 1080p or higher.
- Recorder: QuickTime Player → New Screen Recording, or `⌘⇧5`. Enable the microphone.
- Do one untaped rehearsal of the whole flow.

## Shots

| Time | On screen | Say / do |
|---|---|---|
| 0-5 s | Command bar | "Skydeck lets me work with my Mac using voice or text." |
| 5-15 s | Open a sample app | Say: "Open Notes." Show the app coming forward. |
| 15-35 s | Sample document | Say: "Create a new note titled Demo and write one sentence about the weather." Let the steps run; keep the real pace. |
| 35-45 s | Same session | Say: "Actually, make the sentence shorter." Show the steering take effect. |
| 45-55 s | Result + bar | Say: "Skydeck runs natively on macOS with configurable models." |
| 55-60 s | Title card | Brand mark + "Skydeck" + repository URL. |

## Rules

- Record real behavior. If a step is slow, either keep the delay or cut it with a visible jump cut; never speed the footage up to imply a benchmark.
- Do not show API keys, account names, emails, or personal windows. Blur if needed.
- One successful run before using the footage anywhere.
- If the run fails, stop, fix the provider/setup and redo the take.

## Export

- 1080p MP4 (H.264) named `demo.mp4`, plus an optional short GIF.
- Put the MP4 in `docs/launch/` (or upload it and link it) and add it to the README next to the teaser, labeled as a real recording.
- Update `LAUNCH-POSTS.md` with the demo link.
