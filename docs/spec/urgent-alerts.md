# Urgent alerts and wake-ups

An agent can call attention to something that needs action even when the app is closed. A normal reply stays in chat. **A notification, a ringing alarm and an acknowledgment are three different outcomes.**

## URG-1 · Choose when to interrupt

**User and relayed requests · Mobile §0, 188, 2966, 3194–3213, 3480.** Give agents an explicit tool across configured conversations. Use it for real priorities, such as a request with a near deadline. Never send a push for every message. Use Time Sensitive notifications. The user declined applying for Critical Alerts. A single buzz may not wake someone even with a Focus exception. Reserve repeated ringing for emergencies or an explicit wake request. A call-like experience was suggested. A phone service is unnecessary.

**Available as of 25 Dec 2026 · Mobile §3192–3211, 3520, 4167. Server §1175–1267.** A visible test push was confirmed. The deployed tools were `mobile_urgent_alert` and `mobile_wake_up`. The original wake design tries a 24-second chime every 45 seconds for up to 15 minutes. These were agent choices. These builds required enabling wake alarms separately in Settings. Delivery depends on notification permission, device registration, connectivity and whether the phone can run the alarm action.

**Andrey · 25 Dec 2026, 15:45 · Installed in build 29.** Offer Wake-up Alarms alongside the other permissions during setup so the first emergency does not depend on a visit to Settings. For people who already finished setup, ask once on an active launch if iOS has no decision yet. Skip the prompt during voice sessions and urgent alerts. Skipping or denying alarms leaves voice and chat available. After denial, Open Settings leads to the app’s iPhone settings. The permission display refreshes on return.

**29 Dec 2026 · Andrey lifted the Phase 1 hold.** The iPhone reports 0.1.0 (29) after an in-place update. This build includes the pager fixes in `000092d` that build 28 omitted. `devicectl` confirmed a successful launch. Skiros verified registration. Chief and Andrey confirmed all four device tests passed. W sent one notification and expired, E1 rang on the locked phone and acknowledged on stop, opening E2 prevented the alarm, and canceling E2 by page ID succeeded. Andrey requested retiring both legacy tools after these tests. Use only `mobile_page`, `mobile_page_status` and `mobile_page_cancel`. See the [rollout contract](../../server/urgent.md).

## URG-2 · Make the first glance useful

**Relayed user choice · Mobile §3383, 3401, 3420.** Use a recognizable app icon. Start the title with the need in one or two words, then the deadline, who needs it and the subject. Example — “Fixes by 3pm for Support on checkout”. Avoid “Alert from the assistant”. Keep the need and deadline visible. Give enough detail in the body to decide what to do without repeating the title. Teach senders this format in the tool. Keep lock-screen text safe to display. Phase 1 adds only the level prefix.

**App behavior · Mobile §679, 912, 3752, 3959.** A tap opens the configured conversation. An arrival alone cannot steal another active conversation or talk over speech. Queue the card if necessary. On an ordinary tap, automatic reading is appropriate on recognized headphones or car audio. Stay silent on the speaker or an unknown output unless the user explicitly requests speech. Reply by voice opens the reply path. A newer escalation updates the same visible card. A delayed older alert cannot downgrade it. The updated icon still needs a real notification check.

## URG-3 · Escalate only as promised

**Approved through relay · Server §965, 983–1017. Mobile §3752.** Every Phase 1 page starts with one gentle Time Sensitive notification. Times below run from the start. The sender's expiry always wins if earlier.

| Level | First loud attempt | Repeat interval | Maximum |
| --- | --- | --- | --- |
| W, default | Never | None | Sender's expiry |
| E2 | 3 minutes | 45 seconds | 15 minutes |
| E1 | 1 minute | 45 seconds until minute 15, then 5 minutes | 60 minutes |

The current sender accepts 1 second to 24 hours, with at least 5 minutes for emergencies. Only one page can ring. E1 takes over from E2. Otherwise an overlapping emergency gets the first notification alone and reports busy. Report when no registered phone supports escalation. Warn “Alarm rings soon unless you open this” only when an alarm attempt is planned. Older phones can receive the gentle notification alone.

For example, opening an E2 after two minutes stops it before the first alarm. An E1 with a ten-minute expiry cannot ring for an hour.

## URG-4 · One action stops that page

**Original decision · Mobile §3752, through build 30.** No global Quiet switch or extra Stop, On it or I'm out buttons. Any one of these actions acknowledges the page.

- Tap its notification, choose Acknowledge or Reply by voice.
- Open the app afresh and actually see the pending card.
- Stop its ringing alarm.

**Andrey via Chief · 29 Dec 2026, 15:15 · Installed in build 30.** Replace Read aloud on the card and notification with Acknowledge so the user can stop a page silently. Close only that attempt. The notification action leaves the app in the background. If a tap or fresh app open already acknowledged the page, the button just closes it. X only dismisses. An old card cannot acknowledge a replacement. Ignore Acknowledge for 600 ms on an automatically promoted card to avoid double taps. Reply by voice still works from another notification for the acknowledged page. Keep handling Read aloud from older notifications.

**Andrey via Chief · 29 Dec 2026, 15:36 · Installed in build 31.** Seeing a page stops escalation without promising to act. The app reports seen for a notification tap, notification Acknowledge, voice reply, a fresh open that shows the page, alarm Stop, X or an explicit voice dismissal. Stop locally even offline and retry seen in the background. After alarm Stop, offer that page silently on the next fresh open so the user can still answer. Never rearm it. Discard that offer after display, dismissal, a decision, cancellation or replacement.

On a page card, replace Acknowledge with **I’m on it** (accepted) and **Not now** (declined). Either choice also stops the page immediately, even on a passive card. Protect both choices and X against double taps for 600 ms after promoting the next card. Older alerts without a page keep their single button. Preview choices only close the sample.

Show a small spinner in the chosen button without moving the labels. Send one decision at a time per attempt. Close automatically only when the server confirms the exact page and choice. If confirmation is uncertain, offer the same choice again. Never retry a decision in the background. Show a final conflict or rejection inline with X. X closes without sending a decision or undoing one already sent. An old result cannot close another card.

**29 Dec 2026, 15:46 · Build 31 release check.** After an in-place update on Andrey’s iPhone, `devicectl` confirmed Automation 0.1.0 (31) and launched the app. No live page was sent. The new response buttons and the card after alarm Stop still need a live check.

**Andrey by voice · 30 Dec 2026 · Build 33.** Put **Not now** (declined) on the left and **I’m on it** (accepted) on the right. Keep the same order when the buttons stack. `devicectl` confirmed 0.1.0 (33) on Andrey’s iPhone 16 after the update. No live page was sent.

A passive arrival, an obscured or queued card, recovery from a transient interruption and swiping away do not count. Opening the gentle alert must prevent escalation.

**Implementation contract · Mobile §3763–89, 3822–34, 3851–83.** Stop locally first, even offline. Remember every stopped attempt across restarts. Silence its chime, cancel its pending or ringing alarm, and route promptly without waiting for the server. Retry acknowledgment in the background. When the phone cannot verify that an attempt is active, stay silent. Late retries cannot rearm it. The server may keep trying until it hears back.

**26 Dec 2026 · Chief rehearsal M2–M5, M8 · Installed in build 29.** One durable user-stop record silences the attempt and queues delivery. Server cancellations never create acknowledgments. Recover unsent IDs on launch, unlock, activation and delivery. Retry on reconnection while the process can run, and back off between retry batches while active if the server alone is down. A suspended phone may still miss the server deadline.

The notification extension checks shared stop records at sound handoff and attempts alarm cancellation. The app also checks scheduled alarms against stops when it starts, unlocks or becomes active. Schedule an absolute start before expiry, and cancel if the grant expired during scheduling. A sound already handed to iOS cannot be recalled. If all shared writes fail, the app can remember the stop privately and retry, but the extension cannot see it until repair. Extension access to app alarms still needs a hardware check.

Each loud retry grants at most 90 seconds to start an alarm, bounded by the incident deadline. Never restart an already ringing alarm. That short window lets a long E1 remain under server control.

## URG-5 · Track the incident separately from each attempt

**Andrey via Chief · 29 Dec 2026 · Build 31 installed, server `d486b27` deployed.** A page starts pending. Seen (formerly acknowledged) ends ringing and leaves the page open for an answer or cancellation. Pending pages retain the level expiry above. If Skiros receives seen before that cutoff, the user can answer or the sender can cancel until the sender’s original deadline, unless the page was canceled or replaced. The first decision wins. Accepted or declined can arrive before seen. Later seen reports never change the decision. Repeating the same decision confirms it.

**Phase 1 design · Server §965, 1030–60, 1093–1173.** Agents can send, check status and cancel with a reason. After a timeout check status. Report active, acknowledged, canceled or expired, attempts and push service results. Acceptance by the service proves neither display nor that the person woke up.

Repeat the same incident and level to retrieve its receipt without sending again. An upgrade creates a fresh attempt. An old acknowledgment, cancellation or repeated W must never stop a newer E1. Cancel the current attempt before downgrading. Use a new incident ID to repeat a previously used level. Cancellation stops retries and requests a silent visible update with the level, “Canceled” and the reason. An in-flight alert may still arrive.

**26 Dec 2026 · Chief rehearsal M1, M6, M7 · Installed in build 29.** Bind card text and actions to the same attempt. A text-bearing legacy link must never borrow a fresh page ID. Remove only the canceled attempt and show the reason silently in the foreground. Protect an active E1 from delayed lower levels, but allow a new E2 after the E1 stops.

Chief receives acknowledgment, cancellation and expiry events, plus a 15-minute unanswered event for an E1 still active then, including a busy E1. Preserve events across restarts and retry while Chief is offline. Keep these events out of human chat history. A crash between reserving and sending the initial push can still lose it.

**Server rehearsal S1–S6 · 26 Dec 2026 · Deployed 29 Dec 2026.** Require the observed `pageId` on every cancellation so a delayed request cannot stop a replacement. Recover pending cancellation updates on restart. A silent update can repeat if the server crashes after sending it. Keep Chief callbacks independent of the phone profile list. Drain legacy wakes before upgrading. Omit the alarm promise when the grace period reaches or exceeds the remaining time. Report loss of the last capable token in the same dispatch.

## URG-6 · Test the Lock Screen

**User request · Mobile §4169. Build 10 choice · §4198, 4260–4297.** Settings → Previews → Wake-up Alarm offers one local ring. Warn that it can be loud even in Silent Mode or Focus. End the voice session to start. Give the user time to lock the phone. The app chose 15 seconds after permission, within the user's suggested range. Show the scheduled time, explain denied access, and allow cancellation or stopping even if a voice session starts later.

**Andrey · 25 Dec 2026, 15:45 · Installed in build 29, playback unverified.** Both the Lock Screen test and real wake-up alarms must use the bundled 24-second `Wake.wav` heard in Sounds & Haptics. Both previously requested the system tone by default, so the test did not demonstrate the intended sound.

**29 Dec 2026 · Chief · Installed in build 30.** The bundled wake sound rises gradually in perceived loudness for 15 seconds, then plays at its previous level for the remaining 13 seconds. Each retry starts the 28-second sound from its quiet beginning. This gives the listener time to stop it before full volume.

**29 Dec 2026 · Build 30 release check.** After an in-place update, `devicectl` confirmed 0.1.0 (30) on Andrey’s iPhone and launched the app. No live alert was sent. The new actions and wake sound still need a device check.

**Andrey via Chief · 29 Dec 2026 · Installed in build 32.** Andrey chose option 2 from the Telegram previews for a quieter start. Use the exact `WakeRamp50.wav` for real alarms, the Lock Screen test, the notification service extension and Sounds & Haptics. Each play starts at −50 dB relative to the original chime, rises to full level over 15 seconds and stays there for 13 seconds. Keep the alarm schedule, retries and volume settings unchanged.

**29 Dec 2026, 18:01 · Build 32 release check.** The signed app contained a byte-for-byte copy of the selected sound. After the in-place update, `devicectl` confirmed 0.1.0 (32) on Andrey’s iPhone. iOS blocked launch while the phone was locked. No live alert was sent. Playback remains unverified.

The build 10 installation check did not verify ringing on a real phone. This test sends no page and acknowledges none. It does not prove remote delivery. The [sound preview](audio-routing-and-cues.md#aud-5--try-sounds-without-sending-anything) plays a sample only.

**Open checks · Mobile §3752, 3974.** Verify real tap routing, offline stop, late retries after the app is closed, and how long an untouched alarm rings. Focus filters and a separate chat command for paging are future ideas (Server §965).
