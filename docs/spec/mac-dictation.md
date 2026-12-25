# Dictate into a field and recover mistakes

[Mac overview](mac.md) · [Device controls](mac-controls.md) · [Meeting audio](mac-meetings.md)

## MAC-10 · Speak or send with two controls

**User · Mac §598–602, 753–850, 1028, 1382–1409.** Make both hands-free and push-to-talk available without a separate cleanup key. Preserve speech through interruptions. Never lose a long hold because the user clicked or pressed Shift.

| Gesture | Result |
| --- | --- |
| F5, ⇧F5, supported keyboard mic key, Mouse 5 or right pedal | Tap to start hands-free, tap again to finish. Hold to talk and release to finish |
| Hold right Command alone | Push-to-talk only. Release to finish |
| F16, ⌘F5, Mouse 4 or left pedal | Finish and send. When idle, act as Return |
| Esc | Hide immediately and prevent insertion. Finish transcription and archive silently |

**Current · Mac §751, 759, 783, 816–861, 1088.** Tap versus hold uses 300 ms. For right Command, open the mic immediately, retain the opening audio and show the meter at 300 ms. Streaming services may receive audio then. Releasing or using a shortcut before 500 ms discards this attempt. The system mic light can still appear. From 500 ms on, clicks, shortcuts and window switches preserve speech. Only explicit cancellation stops insertion. Focus safety still applies. Respect existing custom mic-key mappings. Free the earlier right Command-Option chord. Shift-F5 no longer means hands-free only.

**User · Mac §602, 1269, 1304 · Voice §7.** Prefer the Studio Display mic, then the Mac's built-in mic. Never take the Bluetooth headset mic or change system input. Dictation must still work during meeting capture. Phone audio choices are separate.

## MAC-11 · Match the destination

**User · Mac §598–602, 697–718, 810, 991–1014, 1246–1318, 1667, 1701–1739.** Decide from the app at the start. Avoid rewriting a request to an agent. In a message, prefer resolving corrections such as “Tuesday, sorry, Wednesday” to Wednesday. Keep the original available even when that costs another transcription.

| Destination | Expected behavior |
| --- | --- |
| T3, terminals, agents, Heynote and unrecognized apps | Raw by default. Preserve the user's wording |
| Slack, mail, browsers and ordinary messaging | Polished English |
| Telegram, Messages, WhatsApp and Signal | Detect English and Russian. Polish with bilingual support and add the messenger dictionary |

**Current · Mac §751, 1355, 1737, 1801, 1851–1868.** Rules recognize apps, not every site or embedded editor. English elsewhere. Reload private spelling hints each recording. Preserve technical phrases such as “epic spec” and model names. Support an extra messenger vocabulary without affecting Slack. Provider support varies. Aqua polish uses account settings. Its raw service accepts local hints. Keep screen contents out of provider requests. Hold dictation audio in memory only. This does not describe provider retention or meeting files.

## MAC-12 · Choose speed, accuracy and comparison separately

**User · Mac §863–944, 991–1121, 1246–1304, 1605–1739, 1994–2058.** Start sending speech as it arrives where possible. Judge delay from release to insertion. About 0.7–1 second felt acceptable for raw. Multi-second outliers matter more than a good median. Polishing can take longer. Function often got wording right but had long delays. ElevenLabs felt faster. Zoom offered useful live feedback. No permanent winner was chosen.

**Current · Mac §1088, 1297–1316, 1737–1801, 2746–2759.** Show the selected name and comparison state under Dictation shortcuts. Changes apply next time. A fresh setup defaults to Function for both choices. Historical trials used different selections.

| Choice | Available behavior |
| --- | --- |
| Raw | Zoom English Pro and ElevenLabs Scribe Live offer captions. Function streams with a final result. Aqua Avalon 2 processes after release and can simplify corrections even in raw mode |
| Polished | Function or Aqua Voice. Aqua processes after release. Function supplies a separate raw result for recovery |
| Compare | Independent Run All switches for raw and polished, off by default. An extra bilingual-chat option compares Function and Aqua raw even with general comparison off |

The selected result can paste as soon as ready. Another usable result can cover an empty or failed choice. Group results in history. Additional services receive audio and supported hints and may each charge. The original Both mode obscured which result would paste. Zoom polishing was dropped when language support fell short. Function-only polish was later expanded to Aqua. ElevenLabs uses its non-verbatim mode to reduce false starts. Other providers discussed for research are outside the available menu.

## MAC-13 · See progress without covering the editor

**User · Mac §602, 753–787, 928–991, 1334–1476, 1619, 2746–2891.** Keep a silent, small, low, centered waveform. Stable position through recording, processing and result. A lock indicates hands-free. Use animated progress instead of “Writing”. Dismiss short errors promptly. Keep the mint-to-blue waveform and subdued blue controls. Avoid a busy raw badge.

**Current · Mac §1458–1507, 2887 · Mobile §1433, 1620–1670, 1834–1868.**

- Hide Transcript keeps the meter. Split Transcript adds a click-through pane at the right, bottom aligned and growing up. Scroll back without being pulled forward. Return to the bottom to follow. Reject the stretched merged control, center expansion and decorative Live footer. Leave paragraph breaks to the provider.
- Show partials without delaying paste. Zoom's tentative words were useful. ElevenLabs rewrites flickered, so keep earlier words steady, wait for repeated revisions, suppress punctuation churn and avoid blue flashes or shrinking. Share the display behavior with mobile. Never let it alter final text.
- Warn prominently for the final 15 seconds on the meter even when captions are hidden. Current cutoff 9:55 allows a five-second margin before ten minutes. Pulse amber then red for the final five seconds. With Reduce Motion use color alone.

## MAC-14 · Insert safely and recover

**User · Mac §602, 718, 897, 1028, 2060–2094, 2410–2438, 2696.** Auto-paste and Send require the original target. If focus moves, keep the result. Explicit Paste Last should work in the window the user chooses even when the app cannot expose its editor.

**Current · Mac §751, 923, 2099, 2434, 2734.** Check real focus including overlays such as Spotlight. Keep expensive discovery outside the usual paste path. Preserve readable clipboard formats even when one is unavailable. Use nearby text locally for leading space and sentence case. For example, continue after a period with a space. Avoid changing selections, names or terminal input. Preserve original text in history.

| Recovery | Result |
| --- | --- |
| ⌃⌘V | Paste the last dictation. After restart recover raw from the archive |
| ⌃⇧⌘V | Undo polish in place only when the original field, text and selection can be verified |
| ⌃⌥⌘V | Paste raw in the chosen window if replacement is unsafe or unwanted |

Explicit paste still checks secure input, window and any known control. It never sends. Record timings and skip reasons without field or clipboard contents.

**User · Mac §602, 1039–1048, 1121–1133, 1246, 1328.** Keep daily private plain text indefinitely by year, machine and date. Separate entries with three dashes and local [HH:mm]. The filename already carries the date. Search recent dictations, copy any provider's result and reveal older files. Compare providers side by side with separate rows for raw and polished text. Use spacing instead of nested cards.

**Agent choices · Mac §1088.** The current view searches the latest 100 dictations on this Mac. This limit leaves older files intact. The view highlights changed words. When all providers return identical raw text and there is no polished result, it shows the text once.

## MAC-15 · Pause remains open

**Relayed · Voice §446.** Explore interrupting a long dictation and resuming one message. **Proposal only · Voice §459.** Release the mic, retain committed text and the original target, freeze the time budget and resume without an early paste. Choose a key or meter button later. Today finishing and appending creates separate results. Do not advertise pause or reassign ⇧F5.

Evidence includes Dictation, VoiceProvider, VoiceRules in VoiceArchive, VoiceTarget, VoiceJoin, VoiceCaptions, VoiceHUD and PasteboardCoordinatorTests.
