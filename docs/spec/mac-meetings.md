# Join, record and revisit a call

[Mac overview](mac.md) · [Dictate during a call](mac-dictation.md) · [Agent connections](mac-connected.md)

**Three prompts have different consequences.** The calendar offer waits for you. A detected call can start recording automatically. A finish warning can stop recording automatically. The Mac captures **the microphone and all system audio**, including unrelated sounds.

**Live on Acrux · 2 January 2027.** The next real call still needs to confirm the calendar title and invitees, the cleaned window title and the timing of **End recording?**. The Teams probe’s accessibility output in Chrome also needs a live call.

## MAC-16 · Join from the calendar

**User · Mac §3272, 3304.** Check all calendars configured on the Mac, including Google. One minute before a Zoom, Google Meet or Teams call, offer Ignore and a split Join & Record button. Include unanswered and tentative invites because the user often attends without accepting.

**User · Andrey, 2 January 2027.** Use the chosen invitation for the recording title and invitees. A second **Join & Record** should keep the same recording, use the new meaningful title and combine both guest lists.

**Current · Mac §3303–3305.** Skip cancelled, declined and all-day entries. Recognize actual join links, including redirected links and custom Zoom domains. An agenda link alone is insufficient. Refresh on calendar, clock or wake changes and schedule the next offer. Update an open invitation in place when guests respond. No repeating calendar scan.

- **Join & Record** opens Zoom directly or Meet and Teams in Chrome. Start immediately. Keep the event details even if another join arrives while capture starts. Save the title and invitees with the recording and in the recovery file. Manual and detected starts alone never select a calendar event. See MAC-20 for title priority and guest filtering.
- **Join without recording** in the dropdown opens the same destination and suppresses the detected-call offer during joining. Current protection covers an active call and a 90-second window. A late connection may still trigger detection. This action does not stop an existing recording.
- **Ignore** dismisses this invitation. Otherwise it expires at event end. Neither case starts recording. Independently joining a call can still trigger detection.

## MAC-17 · Start now or let detection act

**User · Voice §7, 34, 111, 414 · Mac §3240, 3262, 3272.** Keep manual recording independent of the meeting provider. ⌃⌥⌘R starts and ⌃⌥⌘S stops. Separate keys avoid accidental toggles. The initial icon-only design gave way to a prominent prompt like the finish warning.

**Current · Mac §3221, 3260–3303.** When a supported call appears, offer **Record** and **Ignore** without taking keyboard focus. With no action, **start after 60 seconds** if the call persists. A 20-second false detection ends without capture. Manual start cancels the countdown. Ignore suppresses it for this call. Stopping while still connected also prevents an immediate restart.

Detection serves other features too. It uses mic activity and supporting app or window signals for clients such as Zoom, Teams, Webex and supported Chromium calls. Calendar recognition does not guarantee live detection. Earlier notifications missed calls in an already open client. Watch device changes and recover after wake or audio service restart. Avoid idle polling. While recording, recheck even after a manual start. The Automation MCP exposes this live detection and recording state read-only via `meeting_status` (see [Agent connections](mac-connected.md)), reporting `in_meeting` for either an active call or an active recording and distinguishing `unavailable` from `not_in_meeting`.

The bolt remains available. A separate call indicator hides when idle. Orange means a call is detected without capture, red shows elapsed recording time and health, and gray shows processing. Click for actions, stage or retry. Show start and end prompts over other spaces and full-screen apps.

## MAC-18 · Finish if the user walks away

**User · Mac §2952, 3036–3039, 3240.** A forgotten recording ran for hours and captured unrelated speech. This replaces the earlier menu-only, never-auto-stop choice in Voice §414. Offer **Finish** and **Ignore**. **Five minutes without action finishes recording.** A one-minute timeout was too short for someone walking around during a call.

| Trigger | Ignore means |
| --- | --- |
| Two continuous hours recording | Keep recording. Ask again in one hour |
| A detected call ends | Keep recording. Wait for another call to start and end before raising this reason again |

**User · Andrey, 2 January 2027.** Show **End recording?** immediately when the detector reports the end of a call. Remove the 15-second wait so the user can finish before leaving.

**Current · Mac §3022, 3097.** The end event opens the five-minute countdown immediately. If the call ends while capture starts, show the prompt as soon as capture is ready unless a call has resumed. A new call dismisses an end-only prompt. The independent duration limit still applies. Use elapsed wall time through sleep. Stay quiet until the final minute, then beep every five seconds and every second for the last ten. For back-to-back calls the user can ignore the first end and keep one recording.

## MAC-19 · Keep the audio recoverable

**User · Voice §7, 34–35, 51–52, 111, 237, 382–383 · Mac §2952, 3198–3223.** Capture locally even if transcription, filing or T3 is down. Store working recordings and transcripts under `~/Transient/MeetingRecordings/`. This replaces the proposed Personal folder (Voice §107, 111). Only filed text belongs in the personal knowledge base. Headphones are assumed. Dictation remains available for quick requests. Local speech during a call can still enter the recording. Do not restart for an update during capture. Wait for processing and handoff when requested.

**Current · Voice §141–179, 233–249, 304, 370.** System audio needs permission and macOS 14.2 or later. Keep mic and system sound aligned on separate tracks. Exclude the recorder's own output. Prefer display then built-in mic. Recover from device changes and stalls. Distinguish a broken stream from a quiet pause. Preserve gaps so later speech stays aligned.

Stage locally, recover interrupted work on launch and verify lossless files before discarding temporary audio. Keep a dated working folder per recording, grouped by year, with source, times, health, results and warnings.

**Open.** Capturing only the call app and recognizing several people sharing the local mic are possible later improvements. A one-off trim after a forgotten recording was not approval for automatic deletion.

## MAC-20 · Identify people without inventing speakers

**User · Voice §7, 377, 382–383 · Mac §3177–3240.** Capture real meeting titles and possible participants. People join late. Sample the first **20 minutes**, replacing ten, and restart on each detected end and new call even inside one recording. A combined list is sufficient for occasional samples. Timestamped membership was reconsidered and deferred.

**User · Andrey, 2 January 2027.** Keep calendar invitees separate from people observed on Zoom. Preserve a meaningful calendar title when the call appears later. Remove browser and recording indicators like those captured in the 31 December Teams title.

**Current · Mac §3221, 3238, 3260, 3303.** For Zoom, inspect meeting tiles about every 30 seconds. Keep chat, toolbar text, audio status suffixes and screen-sharing status out of names and titles. The list may be empty. A quick room switch without a detected end can be missed.

Recordings shows **Invited** separately and lets you search by name. Use email when the name is missing. Include eligible organizers missing from the attendee list. Skip the current user, declines, rooms, resources and entries without a name or email. Merge duplicates by email, falling back to name, ignoring case. Keep accepted, tentative, pending and unknown responses. Only observed Zoom participants appear in **Speakers** and the transcript’s `Participants:` header. Keep invitee names and addresses out of logs.

A meaningful **Join & Record** title wins until another meaningful calendar choice replaces it. Blank, “Upcoming Meeting” and generic titles cannot lock the title. Next prefer a Zoom room name, a browser tab recording camera or microphone, a call window, then a generic title. Switching to a weaker tab keeps the stronger title. Other browser tabs need a call provider signature. Playing audio or mentioning “meeting” alone is insufficient. Remove the matching browser and profile, then trailing media, memory and tab status indicators. Reject idle pages such as “Calls | Microsoft Teams” before removing “ | Microsoft Teams” from a real title.

The read-only [Teams probe](../../scripts/teams-ax-probe.swift) inspects the accessibility tree of a Teams window in Chrome or native Teams. It reports structure without page text, titles or URLs. It never switches tabs or enables web accessibility.

**Open.** Mute state cannot establish who spoke. A trial to detect active speakers was prepared. No reliable link from a participant name to a numbered voice was demonstrated. Other clients may have detection without participant lists.

## MAC-21 · Transcribe, review and retry

**User · Voice §7, 393, 399–407, 425–426.** Detect language automatically. Use the Russian dictionary despite the additional cost, reversing the earlier omission. Keep the local owner distinct from remote speakers. Preserve successful work when a later step fails.

**Current · Voice §370–396, 429–444.** ElevenLabs Scribe processes usable tracks separately because combined audio did not support the required speaker separation. Use general and Russian spelling hints. Label the local track as the owner and separate remote voices by number. Merge speech by time. Save each successful result independently. If one track fails, show warnings with any partial transcript. Retry missing work without paying to redo successful tracks. No verified quota follows from trial cost estimates.

Open Recordings with ⌘R in the window. Browse the latest 100, newest first. Show start, duration, manual or automatic source, app, title and people when known. Prefer Summary when present. Show long transcripts read-only. Files lets the user reveal or open audio and text. Distinguish audio saved, transcript ready, sent to T3 and summary ready.

## MAC-22 · File the result once

**User · Voice §7, 111, 251, 272–275, 325, 333, 386, 414.** Use a reusable local T3 connection rather than a public connection or one-off command. Failure to connect must leave the recording usable.

**Current · Voice §304–337, 370–396, 444 · Mac §3022, 3175, 3228.** After transcription, automatically request filing for recordings of at least 60 seconds unless already filed or launched. Short tests still get transcripts. Send to T3 can request filing manually at any duration. Save a stable request identity before sending and remember the resulting conversation so retries cannot create duplicates. Refresh connection status when opening Recordings and retry pending work after reconnecting.

The current handoff opens a fresh dated meeting conversation in the personal workspace with Neon at high effort. **Agent choice · Voice §304–337, 370.** The implementation launches that conversation with T3 full access. The user specified the local connection and left the access level open.

The external ingest-meeting workflow should classify calls, skip junk and tests, copy the full transcript with supported speaker corrections and produce a short sibling summary. File by category and date. Update relevant long-term personal notes before daily or next-action notes. Exclude routine work details. Keep the filing result separate from recorder-owned status so neither overwrites the other.

**Open.** A confirmed launch does not prove downstream filing, speaker attribution or summary quality. The first live calendar and unattended countdown outcomes need separate confirmation. The 2 January changes remove calendar titles from prompt and join logs. The intended private diagnostics also need review.

Evidence includes CalendarMeetingMonitor, MeetingCoordinator, MeetingMonitor, MeetingCapture, MeetingSpeakerReader, MeetingPipeline, RecordingsView, T3MCPClient and the calendar, prompt and pipeline tests.

## MAC-28 · Suggest names for remote turns

**Panel-approved Mac v1 · 27 December 2026 · pending review, unreleased.** Scribe can merge two people or split one voice across numbers. Keep the numbered transcript intact. Before automatic or manual T3 filing, write local suggestions by transcript line to `voice-evidence.json`. Flag mixed numbers and leave uncertain turns unnamed. Exclude the recording being scored from every profile.

Run `--voice-setup` once to download and verify the pinned Community-1 models and attribution. Matching stays offline. Explicitly enroll a known speaker with `--voice-enroll <name> --folder <recording> --remote 4,6` to pool split numbers. Only enrollment with `--setup-if-needed` can also fetch missing models. The local library lives at `~/Library/Application Support/Automation/Voices/voices.json` (0600 in a 0700 directory). The CLI trims names and ignores case when looking up people. Keep custom `--voices` paths outside LifeBase and MeetingRecordings. No part of the path may be a symlink.

Use `--voice-list` to inspect sessions. `--voice-delete <name-or-uuid>` removes the person. Add `--recording <id>` to delete only that recording’s session for the current model and preprocessing versions. Add `--all-versions` with `--recording` to delete every version of that recording.

`--voice-match <folder>` reuses evidence only while the transcript, remote words, library and versions agree. Discard stale evidence before retrying. A custom `--output` may replace only recognizable voice evidence. Short and untimed turns omit `activeFrameRatio` because the matcher skips audio analysis. The CLI reports a missing recording folder as an error. Missing inputs, a failed helper or a 120-second timeout still allow filing.
