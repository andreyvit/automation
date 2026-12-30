# Voice modes and chat

The phone lets you talk to an agent while walking or driving. It also shows the conversation so you can skim an answer, read details or catch up after someone interrupts you. Typing stays in the full chat app. The design assumes a portrait mount, sometimes with navigation on another display, sometimes with Maps covering this app. Hands-free use matters even with a huge button. (Mobile §0 relayed brief, §108, §269, §1713, §1873 user.)

This page describes the phone. See [Turn-taking](turn-taking.md) for speech, drafts and interruptions. References give conversation positions through 25 Dec 2026. **User** means a direct decision. **Relay** means another agent conveyed the request. **Current** describes the build or source reviewed, without promising a device result. Exact dimensions, sounds and timings are adjustable unless the user specified them.

## VC1 · Three modes

The selected chat stays live in the foreground in every mode. Working, speaking, paused and waiting for approval describe what is happening. They do not require extra listening modes.

| Mode | Mic | New spoken updates and answers | How to enter |
| --- | --- | --- | --- |
| Stopped | Off | Silent. Manual Replay still works. | Swipe Stop left. |
| Play | Off | Read all fresh messages while in front. | Tap Play, choose Mic off, or use Send once. |
| Listening | On | Read replies and listen for follow-ups, including while work continues. | Start talking with the large button, Mic on or a listening shortcut. |

**Send once** sends one draft and enters Play. **Mic off** enters Play and parks unfinished dictation. **Stop** cuts off recording and speech immediately, keeps drafts and lets submitted work continue. Stop then becomes **Play**. Play resumes queued replies and enables future speech without opening the mic.

**Andrey via Mobile, 26 Dec 2026 at 13:59 · Build 24.** Muting immediately after “go ahead” must let the send finish. Check the final transcription for a clear handoff or an unchanged draft already approved for sending. Keep ordinary drafts for Mic on. The headset follows the same rule.

**Andrey via Mobile, 26 Dec 2026 at 13:47–49 · Build 23.** Stop keeps unheard replies in that chat for Play or a new listening session. Skip disposable progress and the reply already heard in part. Messages arriving while stopped stay silent. Pause keeps the session open, including the current chat for the Action Button. Stop ends the session so the Action Button can return to the default chat. The old one-reply limit failed when the first reply was an acknowledgment and the result came later. A legacy command called “stop after reply” now means Mic off.

When the phone leaves the foreground with the mic off, stop speaking, including manual replay. On return, show missed messages silently. Current Play can resume for future messages. Do not force Play on every launch. An active Listening session should survive switching to Maps or locking the phone. A call or loss of audio can pause it. A locked start and keeping an existing conversation alive are separate capabilities.

*User Mobile §3271, §3835, §3915, §4051 supersede relay §2636 and early behavior §2682, §3295. Current §4073–4167. The user withdrew the launch change in §3915.*

## VC2 · Controls you can find by feel

- The large bottom area starts listening, sends a visible draft and keeps listening, or cuts speech short to let you talk. An empty tap while listening keeps the mic on. **Never make this tap stop the session.** Hold while listening to pause, even with an empty draft. Resume with a tap. Current hold takes about 0.6 seconds. Holding during playback has no separate effect.
- Center the label, hint and meter as a group within the full bottom control. Leave room for both corner keys even when hidden so Mic off, Clear and Send once never push the group down. Keep the gap between the keys available for tap and hold. Andrey via Mobile, 25 Dec 2026 at 17:07. Phone release pending.
- Use one upper-right key. While listening, show **Mic off** until a draft appears, then replace it with **Send once** so the frequent action stays within reach. In Play show **Mic on** there. A touch that began on Mic off must never send. Andrey via Mobile, 26 Dec 2026 at 14:07, build 25. Keep Clear and Send once integrated into the control. A paused discard can be undone. See [TT2](turn-taking.md#tt2).
- Keep Stop above the large hit area and easy to hit. Start on Stop and swipe left in one motion. Expand the track immediately, move the thumb with the finger and stop at the threshold. A tap or short drag cancels and immediately restores Stop. Show instructions only while pressed. A swipe starting elsewhere cannot stop. Keep sound feedback and an accessible alternative. Clear moves right and affects only unsent words. The default Stop gesture replaces the single tap, confirmation dialog and timed hold tried earlier.
- Use consistent rounded rectangles, heights, backgrounds, type and icon sizes. Align route over Replay. Put speed beside route and let the flashlight fill the rest of the upper row. Put Stop or Play beside Replay, then Plus at the right edge, as wide as speed. Extend flashlight and Plus touch targets to the screen edge. Highlight only the visible key. Keep controls in place when unavailable. Make pressed, pending, unavailable, success and cancel states visible. A silent system picker that appears to do nothing needs feedback.
- Current design uses a black background, large legible title, scrollable conversation, strong contrast and a live mic level above the main control. Keep the newest line clear of controls after layout, including with a pinned alert. Show links and emphasis. A level meter shows loudness, including road noise. It cannot tell you whether the app recognizes words. Settings includes a keep-awake option while charging.

*User Mobile §1973, §2073–2081, §2684, §2892, §2947–2952, §3271, §3425, §3456, §4051. Relay §1997, §2201, §2278, §2307, §2472, §2636. Current §912, §2387, §2677–2687, §2939, §3021, §3454–3478, §4116. Earlier orb size, font and exact colors are design choices.*

**Andrey via Mobile, 28 Dec 2026 at 23:26 · Build 26.** Flash replaces the old Action Button flashlight shortcut. Turning the light on within 10 seconds of the latest Action Button press also runs Stop, even if voice is still connecting. Keep the draft and unheard replies. Turning the light off leaves voice alone. **Andrey, 28 Dec 2026 · Build 27.** Keep the flashlight shortcut quiet. Only the regular Stop control plays the stop cue.

**Andrey, 29 Dec 2026 · Build 28.** The 10-second limit lets you use Flash during a conversation without interrupting it. Count from the shortcut trigger, including startup time. Opening the app normally does not start the timer.

**Controls · Andrey via Mobile, 25 Dec 2026 at 16:33.** To make the flashlight easier to hit and keep more actions within thumb reach, replace the Settings key and its hold menu with Plus. Leave the header free of a gear. Press Plus, slide up and release on a row. Starting nearest Plus, show **Camera**, **Photo Library**, **What can I say?** and **Settings** at the top. A plain tap does nothing. Photos need a selected agent. Help opens the guide directly with Done. These controls and the changes to VC4 and VC6 below were checked in simulator renders. Phone release and physical gesture checks pending.

**Menu reach and Stop · Andrey via Mobile, 25 Dec 2026 at 16:50.** Reverse the earlier Plus order so Camera takes the shortest slide. Match each row to its key’s height (56 pt for Plus, 48 pt for audio). Compact the rows only if space runs out. Use the same boundaries for highlights, haptics and release. Remove the extra Stop hint after release so the key returns to normal immediately. Simulator checks only. Phone release pending.

**Photo delivery · Andrey via Mobile, 25 Dec 2026.** Open Camera full screen and Photo Library in a sheet. After confirmation, let the user keep talking while the photo waits or sends. Show only sent photos in the transcript. An acknowledgment can be lost even if the photo arrived. Allow Discard while queued and Retry or Discard after failure. Show device errors in a dismissible banner without chat details. See [PHN-6](phone-services.md#phn-6--inspect-recent-photos-and-send-a-photo-from-chat). Phone release pending.

**Pending photos · Andrey via Mobile, 25 Dec 2026 at 17:01.** Keep unfinished photos out of the conversation. Between Photo Library and What can I say?, show thumbnails and individual progress for the selected chat. Release there to review the queue. Retry requires a separate tap and Discard requires confirmation. Fill Plus clockwise from the center with a small green wedge at confirmation. Show full completion only after acknowledgment, then fade back. A discard cannot count as delivery. Replaces inline queue controls. Simulator checked, phone release pending.

## VC3 · Start or switch

**Talk to Chief of Staff** starts Chief even if another chat was selected. Pressing again while listening to Chief leaves the draft alone. The separate **Talk to Bot** control targets the configured default when stopped and acts on the current session otherwise. It can still stop empty listening. The on-screen tap rule is separate. A Home Screen widget offers pinned agents. **Walk with Chief** is designed for locked use after setup and mic permission. Current lock controls show status, speed and Stop without transcript. Dismissing the activity ends that session. Test locked launch separately on the target phone.

**26 Dec 2026 · Mobile request, build 21.** Lay out agents in two columns, left to right across each row in server order. Keep their positions stable so people can switch by feel. Scroll by whole rows only when the grid overflows. Leave a spare cell empty.

Show one large chat title. Use existing configured conversations in a stable order for muscle memory. Both gestures and the visible list follow the server order so new agents can take their intended places. The owner requested **Chief, Meals, Therapy, Bubblehouse, Empire, Automation, News** (Chief relay, 25 December 2026 at 18:31 Tbilisi, build 20). News needs no special playback. Refresh the list from server settings. “This App” became “Automation”. Earlier tabs, recent-first menus, a three-column grid and simple next/previous flicks are superseded.

| Gesture | Result |
| --- | --- |
| Put two fingers anywhere | Immediately show the centered grid with the current agent selected. Drag horizontally or vertically. Lift either finger and keep moving with the other without shifting focus. Feel a step per name. Release the last finger to choose. |
| Touch the title with one finger | Show the same grid with no initial selection. Slide onto a name and release. Release elsewhere to cancel. |
| Double-tap with two fingers | Toggle the last two chats. |
| Say “Switch to Therapy” | Park the draft, switch immediately and announce the destination while the new screen is already usable. |

Keep names stationary unless the grid exceeds the screen. Mark the selected agent separately from unread status. Browsing the list must never send or mark a hovered chat read. Keep drafts and pending work with their original chats. Never wait for the spoken confirmation or a network response to draw the selection. Switching during mic-off replay cannot restart listening.

*User Mobile §1249–1348, §1373, §1845, §1873, §1895, §2684, §2739, §3047–3164, §3297, §3422, §4024. Relay §0, §2636, §3364, §3403. Current §1868–1912, §3314, §3412–3454, §4116. Open-ended review threads and a dedicated voice intermediary remain ideas. Server §576–601 records a hold on remote settings and switching. Source support alone does not prove those remote controls are active.*

## VC4 · History, replay and unread replies

**Empty history · Andrey via Mobile, 25 Dec 2026 at 17:14.** Leave an empty chat blank once loaded. Remove the repeated chat name and instructions so only a real delay or failure calls for attention. Show “Loading history…” while waiting or “Couldn’t load history” and Retry on failure. Hide both notices as soon as a turn or draft appears. Phone release pending.

Give the live stream eight seconds to deliver history so a slow first response does not trigger a duplicate request too soon. If it fails or ends first, start recovery immediately. Request one backup snapshot on a separate connection and allow it up to 14 seconds. If that request fails or times out before history arrives, offer Retry. Keep listening for live history during recovery and after a failure. Catch up silently and preserve newer messages.

Open the latest turns on launch, chat change and return. Usually one or two turns suffice. The user considered ten plenty. Current history keeps twenty messages in order. Older paging is optional. Follow the selected chat while visible, including messages begun elsewhere. Stop following it when hidden. Continue tracking work the phone submitted so a missed reply can be signaled.

**Transcript scrolling · Andrey via Mobile, 25 Dec 2026 at 16:47.** Keep the bottom visible as dictation grows, messages arrive, delivery changes or lines rewrap. When a reply starts playing, put its first line below the top fade if there is enough content below it. Keep it there during the next cue, then follow each new spoken reply. Return to the bottom after the last reply, an interruption or a return to dictation.

**Reply controls · Andrey via Mobile, 25 Dec 2026 at 17:07.** Replace each “Tap to replay” line with a small play icon aligned with the delivery check. Keep a 44 pt tap target without adding a wide gutter. Show the icon from the first frame and disable it while its reply plays. Keep the icon visible and the text, button positions and row height fixed through playback so the transcript never jumps (Andrey via Mobile, 25 Dec 2026 at 17:12). Links and inline code keep their own actions. Phone release pending.

**Bottom limit · Andrey via Mobile, 25 Dec 2026 at 17:05.** Never add blank space to align playback. Stop at the natural bottom so a short latest reply stays still through preparation, playback and finish. This replaces the extra padding used in build 17. Phone release pending.

Scrolling back to read takes control. During playback, scrolling farther down a long answer also takes control. Keep the reader’s place through dictation and speech. Show a small translucent down arrow at the bottom right within the transcript. Give it a rectangular tap target as large as the flashlight so it is easy to reach. This replaces the top-right button (Andrey via Mobile, 25 Dec 2026 at 17:11, phone release pending). Tapping it, scrolling to the bottom or changing chats restores automatic scrolling. Explicit replay can resume following speech unless the reader scrolls again. Verified with synthetic conversations and simulator swipes. Phone release pending.

- Load and reconnect silently. A refresh cannot trigger speech, open a link or start navigation. New messages can arrive before loading ends. Do not block sending or speak a message twice when it also arrives through history. A later distinct answer in the same task still counts. Show the server’s corrected text without losing local drafts or pending sends.
- Keep one continuous bubble from dictation through acceptance. Hide voice instructions and delivery notes after reload too. Keep a spoken answer alongside any later visual details. A silent addition must not erase the answer.
- **Replay** starts at the latest speakable assistant reply and follows the selected reply while browsing. Touch down to reveal narrower **Previous** above and **Next**, **Latest** and **Skip all** below. Skip all cuts off playback and clears this chat’s remaining queue without deleting history, dismissing a question or silencing future replies. This separates queue clearing from Stop. Andrey via Mobile, 26 Dec 2026 at 13:49, build 23. Slide past Next and release on Latest to jump straight to the newest playable answer in this chat, even when already there. This saves repeated flicks through history (Andrey via Mobile, 25 Dec 2026 at 17:09, phone release pending). Slide continuously between them with a haptic cue on each change. Release in the center to replay or flick up or down to move one reply. Skip user turns and silent messages. Never repeat an action or enable a disabled mic. See the 16:33 decision in VC2. During real dictation, preserve the draft and signal an arriving answer with a short distinct sound. Make it immediately replayable. A tentative fragment cannot take away that opportunity.
- Only flag replies missed after sending in this session and switching away. Ignore yesterday’s backlog and untouched agents. Use a hollow ring when caught up and a bright filled glowing dot when unread. Selecting the chat clears it. Do not narrate a different chat. The user requested a pleasant, subtle, distinctive beep when a missed reply appears. Current behavior lights the dot silently for progress and beeps for a final answer. Whether every progress item should beep is unresolved.

*User Mobile §1373, §2684, §2739, §3023, §3835, §3915, §3961. Relay §2297 replaces §2201, also §3610. Current §2341, §2393, §2594, §3137, §3636, §4018, §4043–4167 and Server §1046–1267. Initial and reconnect silence were checked live. Fresh-message cases also rely on simulated tests.*

## VC5 · What happened to my request?

1. Play a short send sound when dispatch starts. Let the user dictate again immediately. While sending, show one small gray check at the right edge of the last line. Keep at least 10 pt between the text and the check. Fade it to white when the server accepts the message. With Reduce Motion, change it immediately. VoiceOver gives the delivery status. A second check would require separate proof that the agent received it.
2. Give steady, soft waiting ticks. Current cadence starts five seconds after dispatch and repeats every five seconds even if confirmation is late. Ticks mean waiting. They do not prove connectivity. Resume after spoken progress and while the selected thread still has delegated work, even when the original run is over. Drop the extra signal on stream loss or a chat switch. Andrey via Mobile, 26 Dec 2026 at 13:45, build 23 and server 028c3d7. Stop them when the user starts another message, work finishes or approval is needed.
3. In voice style, answer or ask a needed question right away. Otherwise acknowledge immediately in a few natural words and continue working. Skip routine progress reports. In Listening mode, resume listening when there is no more speech waiting. Never substitute a prerecorded “Working on it”. Avoid repeating a handoff or recapping unless requested or necessary to confirm something consequential. Give the answer first. Keep links, tables and long reference material on screen.
4. A follow-up should steer ongoing work immediately. Do not force it to wait behind that work. Keep a single final result for the same work and prevent a stale failure or old reply from cutting off the next send. Show Queued if the service actually queued it. If approval is required, offer to open the full conversation.
5. On failure, make the error audible and visible and retain the text. Retry temporary failures automatically without duplicate work or another send sound. See Queued dictation below for permanent failures. A failed request alone does not prove a sleeping host. Release any reply held back by the failed send.

*User Mobile §108, §2166, §2788, §2821, §2970–2979, §3213, §3271, §3563, §4024. Relay §2209, §3694. Current §2199, §2799–2819, §3241–3269, §3608, §3717–3750, §4116. The original busy queue and irregular ticks are superseded.*

**Chat appearance · Andrey via Mobile, 25 Dec 2026 at 15:49.** The separate “Sending…” and “Sent” labels and changes in brightness distracted the reader. Keep dictation white and the same size from draft through history. Use the full width available beside the check. Reserve space for the check so sending never changes line breaks. Drafts and failed sends have no check. The original design restored failed messages as drafts. See Queued dictation below. Use light blue for replies so the two speakers are easy to tell apart. Keep links and tap-to-copy code.

**Queued dictation · Mobile relay, 31 Dec 2026 · Build 34 in source, phone verification pending.** Each submitted message keeps its own gray check through Stop, a new dictation and automatic retries. Only server acceptance turns that message’s check white. If retries end without confirmation, remove the check and show **Delivery unconfirmed**, the reason and **Copy** below the original text. The message may have arrived. Copy takes the entire message. Show **Retry** beside Copy only when the app can retry the same message ID in the original chat. Recheck the destination on tap. Never create a new message for a retry. This replaces restoring the message as a draft, so a newer draft stays intact. Keep the reader’s scroll position.

**Check placement · Andrey via Mobile, 25 Dec 2026 at 15:54.** The inline check looked too close to the last character. After comparing two simulator renders, the Mobile reviewer chose a fixed right edge so readers can always look in the same place. Reserve the check and gap on every line, even in a draft. Right-aligned version verified in the simulator. Phone release pending.

**Continuous playback · relayed decision, 25 Dec 2026.** If the answer arrives while the phone is reading an update, go straight to the answer. Play [one cue per spoken message](audio-routing-and-cues.md#aud-4--give-each-sound-a-clear-meaning). Do not restart the mic between queued messages. After the last one, Listening resumes capture and Play keeps the mic off. The user can still interrupt.

**Disposable progress · Andrey via Mobile, 25 Dec 2026 at 15:59. Implemented in source. Phone release pending.** To avoid hearing stale updates after dictation, an agent can start a progress message with `▶ ` (U+25B6, optional text or emoji variation selector, then whitespace and a body). Keep the marker in chat. Omit it from speech, including explicit replay. While dictation or a listening hold blocks speech, skip automatic playback and its cue for marked updates. A newer update or result from the same run replaces only marked progress that has not started playing. Let audible speech finish. Keep unmarked messages, confirmed results and explicit replay. Never infer a shared run when the ID is missing. Leave user text, standalone triangles and triangles inside prose alone.

**Updates during dictation · Andrey via Mobile, 25 Dec 2026, 17:09. Phone release pending.** A follow-up caused the phone to skip an unmarked update it had already received. Read that update once when dictation clears, even if the follow-up steers the same run. Keep rejecting late events from an obsolete turn and superseded final answers. If the audio route fails before playback starts, keep the update for a manual resume in that chat. Honor deliberate interruption, Stop and chat switches.

### VC5a · What goes with the message

Keep reusable voice instructions in one shared guide. The phone supplies local time because the server may be in another time zone. Keep instructions and playback notes out of chat bubbles. The user wants short, natural replies. A rigid paragraph limit was never settled.

**Approved user decision via relay · 25 Dec 2026.** The latest human message sets the [agent’s reply style](phone-services.md#phn-1--answer-for-someone-who-cannot-look-at-the-screen), even for earlier work. Voice style lasts until a human message changes it. It never expires on a timer. Automated wake-ups and quoted voice markers leave it alone. This skill convention governs wording. Listening, Play and Stopped govern what the phone does.

**Build 11 installed · 25 Dec 2026.** The phone puts `$mobile-voice-message` and its local timestamp with UTC offset on one line, then a blank line and the user’s words. The longer header and per-turn word target are gone (`cd7b808`). Queued replies play continuously (`96a57a3`). The server recognizes the shorter header and preserves the user’s text in history (`a02c7c1`, `e789932`). The [release check](README.md#what-was-available-on-25-december-2026) confirmed live server compatibility. A full voice exchange on the phone remains untested.

*User Mobile §108, §2821, §2970, §2979. Relay §2227. Current §2835–2864, §3137, §3213 and Server §900–943. Whether every agent reloads the guide after a reset remains unverified.*

### Voice answers to T3 questions

**26 Dec 2026 · Mobile request, build 21.** Finish earlier speech and wait for one quiet second with no draft before reading a freeform question and its options. Pin the question above the controls, outside history. Let longer questions scroll within the card. Leave the mic off in Play until the user starts it. Hold later automatic speech so the user knows which question they are answering.

Send the next submitted dictation as one freeform answer to that question. A request to defer is also an answer. Never guess a choice. Resume queued speech after acceptance or closure. Keep an unconfirmed answer with the original question through restarts. If it has closed, keep the text for the user to clear. Never redirect it to ordinary chat or a replacement question. See [SRV-07](server.md#srv-07--refresh-history-without-replaying-it).

## VC6 · Adjust while talking

**Andrey via Mobile, 26 Dec 2026 at 13:51 · Build 23, hardware verification needed.** When AirPods are the output, use the media play/pause press to toggle the microphone without submitting words. Muting keeps replies audible. Unmuting during Play speech interrupts it for dictation. Ignore presses after Stop or a route loss. iOS chooses the recipient of media commands, including those from Control Center.

Show actual output and input together in one short label, e.g. **AirPods + USB Mic**. Show the speed beside it. Touch either, drag vertically and release to choose. A tap leaves nothing open. Speed has no popover. Keep common audio pairs nearest the route key and open detailed choices only from the **Audio settings…** row. See the 16:33 decision in VC2. Keep valid choices available after switching away. This replaces repeated taps on plus and minus. Save speed independently for each agent because voices have different natural rates. Start each at the previous shared setting (Andrey via Mobile, 26 Dec 2026 at 13:47, build 23), default **1.5×**, allow fine steps through **1.9×** and **2×**. Current range is 0.5–2× by 0.1 with pitch preserved. The 25 Dec source change (`cd7b808`) removed the reply-length setting and voice commands for word counts. Speaking speed remains adjustable. Settings should let users preview cues and effects. See [Audio routing and cues](audio-routing-and-cues.md).

*User Mobile §1363, §1902, §2149, §2764–2785, §2892, §3297, §4169. Current §1371, §2939, §3314. The [build 10 release check](README.md#what-was-available-on-25-december-2026) confirmed installation and launch. Physical routing and alarms remain unverified.*
