# Automation by task

Automation helps one person get work done across a Mac and an iPhone. On the Mac, stay in the app where you’re working. On the phone, talk to an agent while your hands or eyes are busy. The server takes messages to the right conversation, even when that conversation runs on another computer.

## Where to start

| I want to… | What happens | Details |
| --- | --- | --- |
| Work faster on the Mac | Open the menu bar bolt to find shortcuts. Switch apps, expand snippets, reuse copied text, or paste several clips into successive fields. Change a coding model from the keyboard or keypad without losing the draft. | [Mac guide](mac.md) · [Controls](mac-controls.md) · [Clipboard](mac-clipboard.md) |
| Dictate into another app | Tap F5 to start and stop or hold it to talk. Check captions, compare raw and cleaned-up text, or recover words if focus moved. Esc prevents insertion but the transcript can still be saved. | [Mac dictation](mac-dictation.md) |
| Join or record a meeting | A calendar offer waits for a choice. A detected call can **start recording after 60 seconds** unless ignored. The Mac captures the mic and all system sound. Review the transcript or retry processing afterward. | [Meetings and automatic stop](mac-meetings.md) |
| Talk on a walk or keep up while reading | Choose an agent. Listening lets you speak. Play reads new messages with the mic off. Stopped keeps the chat visible and silent. Switching agents parks your draft. | [Voice modes and chat](voice-modes-and-chat.md) |
| Finish a thought without being cut off | Pause naturally, say “Over” after a request, or tap to send. Therapy gives reflection more time. A send sound means an attempt started. A gray check turns white when the server accepts the message. | [Turn-taking and delivery](turn-taking.md) |
| Hear replies on the right device | Check the actual mic and output, interrupt speech, or turn off voice interruption in noise. See which device choices are temporary and what the sounds mean. | [Audio routing and cues](audio-routing-and-cues.md) |
| Get someone’s attention urgently | An agent can send an explicit urgent alert. Ordinary replies stay in chat. A push service accepting an alert gives no assurance someone saw it. | [Urgent alerts and wake-ups](urgent-alerts.md) |
| Have an agent make a phone call | **Draft spec · Not implemented or approved for build (2 January 2027).** This research-backed draft covers calls to Georgia, approval before dialing and taking over by phone. | [Live calling (draft)](live-calling.md) |
| Give an agent access to the phone | Pair once. With the relevant permissions, retrieve recent photos, open a link or hand a destination to navigation. Health sync exports daily snapshots separately. | [Phone services](phone-services.md) |
| Reach an agent without the app | Send text, photos or a voice note through the private Telegram bot. Reply to an older answer to target its conversation once. A configured external event can also start a fixed task. | [Server and message delivery](server.md) |
| Coordinate family reminders | The separate family Telegram bot uses the family schedule for playful reminders. Agent chat is still off. | [Family reminders](server.md#srv-13--family-reminders) |
| Let agents work on the Mac | Authorized agents can use Calendar, Reminders and Contacts. Shared skills become available to multiple agent apps. | [Mac agent tools](mac-connected.md) |

## Priorities that explain the controls

The user made these choices explicitly. The wording and grouping here summarize them.

- **P1 · Keep the current work intact.** Changing models should leave the editor focused and the draft untouched. A long phone dictation can be irreplaceable. Save it through interruptions and provide a deliberate way to clear accidental capture. Mac §112, §179–297 and Mobile §2718, §2892.
- **P2 · Make voice usable with the screen occupied.** A map may be open or the phone locked. Support hands-free conversation and interruption, with touch as a fallback. This does not require a native car display app. Mobile §108–110, §1433, §1713, §1873.
- **P3 · Separate speaking, listening and ongoing work.** “I’ll check” may precede the useful answer. Send once keeps reading fresh replies in the foreground. Stop silences the phone while submitted work continues. The earlier one-reply design lost that second message. Mobile §2684, §3835, §3915.
- **P4 · Avoid unwanted recording and needless work.** A passive indicator was easy to miss. After a detected end or two hours of recording, a five-minute warning can finish capture unattended. Prefer events and stop unnecessary work when a view disappears or a device disconnects. Mac §1909–1929, §2952, §3036–3039, §3240–3272 and Voice §7, §414.
- **P5 · Reserve interruptions for urgency.** An agent must deliberately request an alert for something that needs attention. The user rejected alerting on every message. Mobile §2966, §3139, §3194–3213.

These priorities explain separate decisions. Their order is editorial. The user did not rank them against each other.

## What was available on 25 December 2026

The guide describes implemented behavior unless marked otherwise. It assumes the relevant apps, accounts, devices and permissions are ready. Installation reports below are historical. Check the running version before relying on them.

- **Live history.** Build 9 introduced Play and was registered with the server. The server released live chat history separately. A reconnect was checked for silent catch-up. Fresh delivery in that release check used simulated messages. Mobile §4167 and Server §1175–1267.
- **Build 11 installed.** On 25 December, `devicectl` confirmed the in-place update on the iPhone. The live server passed voice header compatibility and `mobile_links` checks. Both hosts had voice skill `124c031`. All 25 synthetic cases passed. **The checks did not include a full voice exchange on the phone.** Existing agent sessions may still use cached instructions.
- **Build 10 installed.** The 25 December release check confirmed the signed app installed and launched on an iPhone. All 327 core tests passed. The audio and preview changes landed in `44c6dce`. A separate fix in `06f6b0b` honors a manual Speaker choice before Play starts speaking. Both reached `origin/main`. **Physical routing and alarm behavior remain unverified.** See [audio choices](audio-routing-and-cues.md) and Mobile §4169.
- **Held.** The new W/E2/E1 pager rollout remained on hold even after registration. The earlier urgent alert and emergency wake tools remained in service. A newer phone build alone does not release the hold. Actual alarm playback was unconfirmed. Mobile §3480–3520, §3752 and Server §1230–1267.
- **Daily HealthLog and raw archive live.** Since 25 December, Skiros adds completed Health days to the monthly HealthLog files and keeps the exact phone exports in `Archive/Health`. The first live runs passed. The first scheduled run is unverified. A file staged on the Mac does not mean the daily log changed. See [PHN-7](phone-services.md#phn-7--deliver-health-days-without-losing-corrections) and Mobile §3034–3137.
- **Check before promising.** Server controls for changing voice speed and switching agents appear in source. The user requested them in Mobile §1373. Rollout remains unconfirmed. Local voice commands can work independently. Server §576–601, §789, §836–857.

## How to read and maintain these specs

The pages describe what a person should experience and why. The [installation and shortcut guide](../../README.md) and [phone voice guide](../mobile-voice-guide.md) cover operation. If an older guide says recordings never stop automatically, use the [later meeting decision](mac-meetings.md). A calendar invitation alone never starts a timer to record.

Keep each decision’s short ID when revising it. Cite the source beside the choice. For example, Mobile §3915 means message position 3915 in the Mobile conversation. Positions are local to each conversation. A date identifies the review or report, not the date every choice was made.

Direct user decisions take precedence over earlier preferences. Label relayed requests, agent proposals, observed behavior and unresolved questions separately. A test can show how a feature works without proving the user chose that design. Preserve explicit constraints, examples and reasons. Leave other implementation choices open. When a choice changes, record what it replaced and why. Keep release status separate from approval.

**Review scope.** The 25 December review covered 1,953 messages, including replies and relays. Mobile contributed 869 through §4203, Mac 737, and Server and Voice 347 combined (280 and 67). Later Mobile references above §4203 and the 25 December build 10 and 11 release checks are supplemental evidence outside these counts. The review covered the available message streams, not every related conversation, tool action, attachment or linked document. Some Mobile entries had no usable text (§1671, §2343, §2356, §2403). Others appeared incomplete (Mobile §1658, §1986, §4196, §4201 and Server §1058, §1157, §1249). Missing words and images do not establish approval. The summaries omit private examples and identifiers.
