# What you hear and which mic listens

The phone should pick a useful combination on its own. You can change it in one gesture. **A private reply must not spill onto the speaker when headphones disappear.**

**Build 10 · 25 Dec 2026.** Installation and launch were verified on an iPhone. Physical routing and alarms still need device checks. See the [release record](README.md#what-was-available-on-25-december-2026).

## AUD-1 · See and change the live devices

**User choice · Mobile §108, 269, 1916–1988, 2149, 2764, 2892, 3297.** A driver may need the phone screen for navigation. A walker may use a clip-on mic and headphones. Show the actual input and output together, even when the system ignored a preference. The waveform shows how loudly the phone hears sound, including road noise. It cannot tell you whether the app understood words.

- Use one short line without a redundant icon. “AirPods” means both ways. “AirPods + iPhone” means listen through AirPods and speak into the phone. Offer “AirPods + USB Mic”, corresponding Bluetooth choices and “Speaker”. Avoid long personal device names.
- Touch the label, slide vertically and release to choose. A tap leaves the list open. Put common pairs first and separate output and mic controls below for cases like two USB mics. Keep available alternatives visible after switching away. Support voice selection too.
- Show whether a selection took effect. If the system requires its own output picker, direct the user there and let them choose the mic afterward. Never label a saved preference as active. A USB receiver that the phone has not recognized cannot appear as a working mic.

**Implementation examples · Mobile §2124–47, 2419, 2890–2939, 3314.** One receiver appeared after reversing the plug. Device discovery can change when listening starts. Refresh on hardware changes and wake. Speed uses the same drag or tap pattern, replacing plus/minus buttons. Current steps are 0.1× from 0.5× to 2×.

**Setup limitation · user reports Mobile §1317, §1356, diagnosis §1320, build 10.** The “10-Second Voice & Mic Check” records only four seconds and waits 700 ms for the transcript to finish. Long phrases or late words can be cut off. Try a short phrase. These limits apply to the setup check, not normal conversation.

## AUD-2 · Make a fresh choice only when needed

**User choice · Mobile §4169.** Choose afresh on launch or after **10 minutes without a voice session**. Five minutes could be a short errand. A speaker selection for sharing in the car should not carry into a visit an hour later. No need to save overrides through a process restart.

Prefer AirPods **output with the iPhone mic** over using the AirPods mic. A USB mic wins over the phone mic. Allow AirPods-only when the user wants to walk away from the phone.

During a session or short break, keep the choice for each side separately. A new device can replace only a function it supplies, and only if it ranks above the device in use. Replace a lost function with the best remaining option. Ignore removal of unused devices.

| Starting choice | Change | Expected result |
| --- | --- | --- |
| AirPods both ways | Connect a USB mic | AirPods + USB Mic |
| Speaker chosen with AirPods available | Connect a USB mic | The room still hears replies. Only the mic changes. |
| AirPods + iPhone with unused USB attached | Unplug USB | Nothing changes. |
| AirPods + USB Mic | Unplug USB mic | AirPods + iPhone |
| Private headphones | Disconnect between replies | Pause before a reply can play publicly. |

The user discarded an earlier plan to rank whole pairs against the best pair remembered at selection time. An editable device ranking was an idea only.

**Build 10 choices · supplemental Mobile §4245–4304 and `44c6dce`.** The app counts Play as active even between replies. Voice commands change the output temporarily. Older phrases such as “default to AirPods” still work as temporary choices. No command saves a permanent default.

Current mic order is USB, wired headset, phone, then wireless. Output order is wired or actual USB output, wireless, then speaker. A USB mic alone supplies no evidence of playback. Keep a recognized active car route together at startup. Exact ties and unusual accessories remain adjustable. The system may refuse a combination.

## AUD-3 · Keep speech private and intelligible

**User choice · Mobile §1423–43, 1521, 1693–1720, 1751, 1804.** Keep a conversation going when the user opens another app. Ignore the app's own voice. Preserve the first syllable of a genuine interruption. Skip speaker echo checks when actually listening on headphones. Merely pairing them changes nothing. Keep protection on the phone speaker and known car speakers. Offer tap interruption if voice interruption is off or unreliable.

**App behavior · Mobile §912, §1752 and supplemental §4243–4304.** A call or loss of private output should pause speech until deliberate resumption. Check again before playing after an idle gap, including in Play. If the user deliberately selects Speaker before Play has made a sound, the first reply should play there. The separate fix in `06f6b0b` covers that case. Automated tests distinguish this choice from losing headphones before or between replies. Generic Bluetooth speakers may be misidentified. Real car, locked walking and simultaneous speech remain hardware checks. No requirement for native CarPlay or changing headphone transparency.

## AUD-4 · Give each sound a clear meaning

**User choices and relayed requests · Mobile §2297, 2636, 3213, 3563, 3694, 3961, 4024, 4169.** Feedback must let the user move on without waiting for a network reply or spoken confirmation.

| Cue | Meaning |
| --- | --- |
| Ready | You can speak. |
| Microphone off | A descending pair confirms mute by ear, distinct from Ready. Andrey via Mobile, 26 Dec 2026 at 13:58 · Build 24. |
| Send | Dispatch started. Start the next thought now. Only the Sent indicator confirms acceptance. |
| Soft tick | Still waiting. First at five seconds, then every five seconds, even on a slow connection. |
| Error | Saving or sending failed. The words stay in the draft or the [delivery queue](turn-taking.md#tt2). |
| Reply waiting | A reply arrived during genuine dictation. Replay is available. |
| Other chat | A distinct, pleasant, subtle sound for an unseen answer after sending in this session. Ignore untouched chats and old history. |
| Before speech | Play once before each spoken message, even when several play back to back. |
| Stop progress and stopped | Distinguish the gesture in progress from a completed stop. The old timed hold is gone. |
| Device change | A short, distinctive mic-like sound during a session only. Try the previous output first. It may already be gone. |

**Build 34 in source · 31 Dec 2026, pending phone release.** For voice messages, play Send after the phone saves the submission. Give one error cue if saving fails, the first delivery attempt fails or retries stop. Keep retries silent after Stop. See [TT2](turn-taking.md#tt2) for the incident and recovery choices.

**USB mic warning · Mobile §4776, 25 Dec 2026, 15:52. Updated by Andrey at 17:25. Implemented, pending device verification.** While listening, play the device change sound once if the active USB mic disconnects and the same output remains available. Keep private output private.

Andrey heard a false alarm two seconds into an ordinary pause. A noise gate can turn silence into flat samples. The app no longer checks for flat samples or missing audio callbacks. If a wireless transmitter stops while its USB receiver stays connected, there is no warning. Any future signal warning must use a sound distinct from the device change cue.

**Relayed decision · 25 Dec 2026.** An update followed immediately by an answer gets two pre-speech cues. A long answer split into several audio chunks gets one. A screen-only message gets none. Keep playback continuous, without a mic restart or Ready sound between queued messages. See [what happens after the last message](voice-modes-and-chat.md#vc5--what-happened-to-my-request). Device verification is pending.

**App choices · Mobile §2341, 2939, 3260, 3745, 4018, 4198.** Stop ticks for new dictation or approval. Avoid double send sounds on acknowledgment or retry. Other-chat progress lights the unread dot silently. The final answer sounds. Replace sparse irregular ticks and canned “Working on it” with steady ticks and meaningful agent speech. Let the action happen while its confirmation plays. Exact sound design and timing beyond the requested rhythm can change.

## AUD-5 · Try sounds without sending anything

**User request · Mobile §4169. Build 10 design · §4197–98, 4260–78.** Settings → Previews lets users learn effects without involving an agent. Sounds & Haptics offers the ten cues above, selection, mic tap and successful stop vibrations, a sample urgent card with local narration, and the wake sound with a loudness warning. Let users stop playback. Build 10 required ending voice use before starting previews. The system default notification tone cannot be previewed directly here.

**Andrey via Chief · 29 Dec 2026 · Installed in build 30.** Acknowledge and X close only the sample card. Use Sample alert narration to play or stop the on-device voice separately. No preview acknowledges a real page. Warn before playback that the 28-second wake sound starts quiet and gets loud over 15 seconds. It stays at full level for 13 seconds.

**Andrey via Chief · 29 Dec 2026 · Installed in build 32.** Both wake previews use [option 2](urgent-alerts.md#urg-6--test-the-lock-screen). Warn that the sound starts almost silent and gets loud over 15 seconds. Tell the listener not to turn up the volume during the quiet start.

The [local alarm test](urgent-alerts.md#urg-6--test-the-lock-screen) schedules a real alarm. Playing the sample sound does not schedule an alarm.

**AUD-5 update · Andrey, 25 Dec 2026 at 15:45. Implemented, pending installation and device checks.** Andrey heard the previews through the quiet call earpiece, even the wake sound. Play cues, sample narration and the wake sound through the iPhone loudspeaker when using the phone’s own output. Keep headphones or another selected accessory private. If that output disappears, stop instead of moving the sound to the loudspeaker. Idle previews use media volume and leave the microphone off. This change does not choose the sound for a real alarm.

**AUD-5 update · Relayed request to hear the device cue while listening, 25 Dec 2026. Implemented, pending device verification.** While listening, try any short cue or the waiting tick through the current voice output. The microphone stays on. Real cues, speech and route changes stop the sample. If the route is changing, the audio engine is idle or speech is playing, wait until listening resumes or end the session. Sample narration and the loud wake sound still require ending voice use.
