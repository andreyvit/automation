# Turn-taking

Let people think aloud without losing words, sending half a thought or talking over an answer. In [Listening mode](voice-modes-and-chat.md), the phone keeps listening while the agent works. The user can interrupt by voice. A tap is a backup.

The user accepted taking turns if it feels continuous. A live intermediary, a particular speech service and running recognition on the phone are implementation choices. Cloud processing is acceptable. Keep real conversations out of public code, examples and tests. References give conversation positions through 25 Dec 2026. **User** marks direct decisions, **relay** marks requests through another agent and **current** describes source or reported behavior. Timings are starting points for tuning.

*Mobile §0 relay, §108, §110, §1443 user. The later continuous-listening requirement supersedes the early proposal to turn the mic off during speech (§94).*

## TT1 · Decide whether the user is talking to the agent

Recognize English and Russian, including a switch between them. Restricting the language choices addresses short phrases misidentified as unrelated languages. Keep the user’s words, including hesitations, for the agent. Do not silently rewrite them into polished prose.

When the draft is empty, decide among three possibilities.

| What the phone hears | Expected behavior |
| ---|---|
| Speech directed to the agent | Reveal the draft, including the beginning. Continue collecting the thought. |
| Background conversation or noise | Leave the draft empty. Let the agent continue. |
| Too little evidence | Keep transcribing without showing the tentative words. Reconsider as evidence arrives. Do not throw away the opening words or treat them as a command. |

**Andrey, 26 Dec 2026 · In source, awaiting phone release.** A speaker can start a new topic by telling a story or describing a plan. Show the draft once the thought takes shape, even mid-sentence. A report that the app is missing speech also counts. An opener alone can wait. Keep nearby conversation, broadcasts and playback echo out even when they mention the same subject. The old check stayed uncertain for 48 seconds during one topic change. Deciding when to send remains separate.

Use the preceding question from this chat. After “Should I use the short version?”, “Yes, absolutely. Over.” is a meaningful answer. Without that context, “yes” could be a bystander. Current behavior gives a shortcut to an answer after a question played within about 90 seconds.

**Andrey via Mobile, 26 Dec 2026 at 14:00 · Build 24.** Once the recognizer has words, offer **Tap to send** even while the intent check runs, fails or treats them as background. One tap sends the hidden words as text. The user can overrule a missed detection without repeating the message. Keep those words out of automatic sends and commands until confirmed.

A cough, throat clear or uncertain fragment may briefly delay an answer. It cannot swallow it, even if the sound comes just before playback starts. Resume after quiet and retain uncertain words for clarification. Current hold is about two seconds. Test both orders of arrival. The original reports did not establish what sound the phone picked up.

*User Mobile §108, §1880, §2941, §2947, §3972, §3995, §4061. Relay §1889, §3316, §3324. Current §1906, §2965–3021, §3321–3334, §3988–4123. The earlier behavior of showing everything or dropping uncertain samples is superseded.*

<a id="tt2"></a>
## TT2 · Protect long dictation

- Keep a separate draft per chat. Switching parks it without sending. Return to the same words. Pause, Stop, a network break, recognition restart or a long speech segment must not wipe it. Never move it silently to another destination.
- Save visible dictation frequently, including partial words. The user asked for recovery within a few seconds after a crash, force quit or update. Current saves happen on changes. Reopen after an in-place update and recover each chat independently. Deleting the app can remove local drafts. Flag storage failure.
- Hold to pause with or without text. Tap to resume. To allow a full 15-minute thinking break, pause the mic after 20 minutes of inactivity with or without a draft. Keep unsent words. A long thinking pause is never permission to send. Play has no idle cutoff. While the app is open, keep reading new replies even after hours of waiting. **Andrey via Mobile, 25 Dec 2026, 17:04. Implemented in source. Phone release pending.**
- Persisting accidental capture makes **Clear** essential. Swipe right from Clear to remove only unsent dictation. A short release cancels. Stay listening if already listening. Never submit the text or delete history. Current listening Clear is immediate. While paused, a discard offers five seconds to undo. Undo restores text still paused.
- Keep the bubble visible through sending. After dispatch the next words start a new draft immediately. If sending fails, recover the failed text without erasing the next thought. Retries must not create duplicate submissions. See [delivery feedback](voice-modes-and-chat.md).

**Andrey via Chief, 31 Dec 2026 · Build 34 in source, phone release pending.** After a 5,297-word send, Stop and a network failure left the message undelivered. Save each submission on the phone before releasing its draft. If saving fails, keep the words in the draft and report the error. If Stop, Replay, a chat switch, an urgent alert or a connection loss interrupts final transcription, queue the available words once. A deliberate discard cancels the send. Stop silences the phone. It does not cancel delivery.

- When a bot’s destination changes, park its draft and any open answer with the original destination. Restore them when that destination returns. If the route temporarily disappears, keep the draft with its original destination. A first dictation without a known route can resume on the first confirmed route. Refreshing the route never submits it. Keep conflicting or unassigned drafts and answers separate. Offer **Copy** for each parked text in that bot’s chat, even if the original destination never returns.
- Send queued messages in order per chat. Keep each gray check until a receipt or matching run event confirms acceptance. A receipt can confirm delivery without a run to follow. In that case, the selected chat gets the reply through live history.
- Retry temporary failures with backoff, including after reconnect, foreground return or relaunch. iOS can suspend delivery while the app is in the background. Reuse the exact wrapped text, command and message IDs, installation, server, bot and route. Never send to a changed destination.
- Keep unconfirmed text available to copy, separate from newer dictation. After three consecutive dispatch rejections, pause and offer Retry with the same IDs. Honor the server’s retry deadline. A conflict or changed route allows copying only. Check the chat before sending a new copy.

*User Mobile §108, §1443, §2718, §2892, §3023, §3271. Relay §2636. Current §1188, §1878, §2736–2762, §2939, §3137, §3348, §3717–3750. Force quit and in-place reinstall were exercised in a simulator.*

## TT3 · Calm captions

Show live text early enough to catch recognition mistakes. Hold earlier spellings steady, suppress punctuation and capitalization flicker, preserve meaningful symbols such as −5, --force and C#. Current previews require two consecutive matching revisions before replacing or retracting earlier words. Reset when recognition finalizes a segment or reconnects.

Use the same stabilization behavior on Mac and phone. The user asked for shared code. Avoid bouncing transitions, a jumping colored word and scrolling on every partial change. Scroll as the draft grows taller. A delayed preview must never change the actual recognized text, command decision or sent message.

*Mac §2746–2762, §2889–2891 user. Mobile §1620 relay, §1834 user, §1640, §1843–1868 current. A highlight useful with another recognizer was rejected for this caption stream.*

## TT4 · Know when to send

No magic word is required. Wait after an incomplete clause, a request for time or background with no ask. Use meaning and recent conversation as well as the pause. A manual send bypasses the wait.

| Situation | Decision | Current timing after stable text |
| --- | --- | --- |
| Chief, Bubblehouse or Automation | Send a complete question, actionable request, answer or clear handoff. | About 1.2 seconds |
| Therapy | Allow long reflection, even after a complete sentence. Require a direct question to the agent or a clear invitation to respond. Silence alone never sends. | About 2.5 seconds. Show Holding after about eight seconds. |
| Clear separate closing phrase | Check sooner, including in Therapy. Still allow the user to continue. | About 0.85 seconds outside playback and echo checks |

After deciding to send, allow about 0.6 seconds to continue. If new words arrive, cancel the countdown and reassess. Keep the mic ready through dispatch and processing. Recognition and network delays add time. Do not mistake a stalled request for a deliberate thinking pause.

- “Check tomorrow’s schedule. Over.” hands over the floor. Other examples include “Go ahead”, “Send it”, “Приём” and “Отправляй”. Treat a radio-style ending as a handoff even with imperfect punctuation. Do not send an empty “over”.
- “Think it over”, “Don’t send it”, a quoted command or a request to send an email tomorrow can contain the same words. Judge the entire request. Do not treat the embedded phrase as an immediate control.
- “Let me think” means wait. A reflection in Therapy can be grammatically complete without asking for an answer. “What do you think?” explicitly invites one.
- A loud road can hold the meter high indefinitely. Current behavior lets a sound spike defer a check once per unchanged draft. Repeated noise alone must not keep resetting the timer. New words and genuine corrections can restart it. Test a closing phrase that repeatedly disappears and returns during recognition. Revisions can still cause delay.

*User Mobile §108, §247, §267, §1423, §1834, §3271–3275, §3336, §3563, §3638. Current §456–499, §1431, §3283–3352, §3648–3692. The user suggested Jev for judging intent. Its model, thresholds and division of work with simple phrase checks are replaceable. Review found end detection dominated some delays. Road noise was not proven for every miss.*

## TT5 · Commands are deliberate

**Guide · Andrey, 25 Dec 2026 at 16:33. Source change, phone release pending.** Open **What can I say?** directly from the voice screen so people can look up commands without going through Settings. Saying “What can I say?” or “Что я могу сказать?” opens the same searchable guide. Use English for controls, headings and explanations. Keep spoken phrases and examples in both English and Russian.

Keep the help and actual commands consistent. The goal is voice access to every action. Current coverage includes playback, agents, drafts, speaking speed, interruption, audio, settings, sync and alerts. Setup and destructive actions keep their normal safeguards. Full parity is unverified.

**Build 11 installed · 25 Dec 2026, `cd7b808`.** The phone removed the reply-length command in both languages. “Set speed to 1.2” still changes how fast the agent speaks.

| Example | Effect |
| --- | --- |
| “Stop listening” / “Перестань слушать” | End the voice session promptly. Submitted work continues. |
| “Stop talking” during playback | Cut speech short and keep listening. |
| “Replay” / “Повтори” | Read the latest assistant answer here. Previous skips the user’s turns. |
| “Switch to Automation” / “Переключись на терапию” | Switch to the named agent and park existing text. |
| “Clear draft” / “Отмени диктовку” | Discard only the unsent dictation and keep listening. |
| “Send and stop listening” | Submit and enter Play. Read subsequent updates too. |

**Build 10 · `44c6dce`.** “Use AirPods” changes the output temporarily. Older phrases such as “default to AirPods” and “по умолчанию AirPods” do the same. Voice commands cannot set a permanent audio default. See [when device choices reset](audio-routing-and-cues.md#aud-2--make-a-fresh-choice-only-when-needed).

Act on confirmed words directed at the phone. Never execute a partial, negation, quotation, corrected-away phrase, dictated document or the agent’s own voice. If uncertain, keep listening. Fast exact matches are fine. For switching and clearing, accept high-confidence recognition variations too. “Switched automation” may mean “Switch to Automation”. Require stronger evidence for deletion. Pause to give Clear separately. If recognition joins it to the notes, require an explicit separate sentence such as “Voice command, clear draft.”

**Open question.** The earlier guide says bare “stop” after an interruption can end the session. Current handling can consume it while leaving the mic open. Do not rely on bare “stop” to turn the mic off. The explicit commands above distinguish the two outcomes.

*Relay Mobile §2239, §2636. User §3297, §3336. Current §1659, §2242–2276, §2682, §3314, §3342–3357, §4116. The user rejected exact-only matching for critical switches and Clear.*

## TT6 · Let the user interrupt without losing the answer

Distinguish when the user speaks from whether they want the floor. Keep the beginning of an interruption. A tap during playback always interrupts immediately. Offer **Interrupt by Voice** off if the room defeats hands-free use.

| What happens | Expected result |
| --- | --- |
| User continues while the agent works | Listen now. Let new instructions steer the work. Keep superseded answers visible and silent. Speech alone does not cancel an action already underway. |
| Agent answers during genuine dictation | Protect the draft, give a short arrival cue and make the answer replayable. |
| “Uh-huh”, “I got it”, a cough or a false word from noise | Continue the answer. A failed intent check must not end listening. |
| “Wait, I meant Tuesday” | Yield the floor. Preserve “Wait” and “Tuesday”. |
| “Repeat that, please” | Replay locally, without asking the agent to redo work or reopening anything. |

Report to the agent on the next turn whether the previous answer never played or played partly. Estimate the stopping point from actual playback, including speed changes. Include brief nearby wording when reliable so “continue from there” makes sense. Use a less specific report when timing is missing. Playback is evidence of what the phone played, never proof of what a person heard.

*User Mobile §1443–1461, §1507, §1804, §2788, §3972–4061. Relay §2297. Current §1502, §1518, §1646–1701, §1828, §2341, §2819, §4116. The user asked about cancellation. Letting work finish or steering it is the implemented approach.*

## TT7 · Avoid hearing the agent as the user

Protect the actual speaker output, including known car speakers. With headphones playing, skip speaker-specific volume dips and repeated-word filtering. Still check for intentional speech. A paired headset in its case changes nothing. An external microphone alone says nothing about the output. Some wireless speakers look like headphones.

The current phone reduces speaker echo, keeps about 0.7 seconds of recent mic sound and briefly lowers playback to see whether the mic gets quieter too. It checks for speech and intent before giving up the floor. These methods can change. The required outcomes are below.

- **Only echo.** Never send the agent’s words back or close the mic. Clear automatically only with strong evidence from both recently played words and the speech check. Allow small recognition errors.
- **Both voices.** Preserve the user’s correction and warn the agent about possible leaked words. If the agent said “The train leaves” and the draft adds “actually, tomorrow”, preserve the correction.
- **Uncertain repetition.** Keep possible user words available for review. Block automatic sending of suspected playback. Let the user continue.

Test cold starts as well as warmed-up playback. First confirm real audible sound. A silent test once passed because nothing played. Try quiet playback alone, then a second speaker interrupting, then another turn. Check the first syllable, false sends, lost replies and whether the mic still works. Repeat with road noise, navigation, another app in front and headphones with different mics. Quiet trials passed in this period. They do not establish reliable interruption in a moving car, a locked walk or every audio combination.

*User Mobile §1423–1437, §1468–1482, §1521, §1682, §1693, §1723, §1738, §1751, §1761–1774. Current §1476–1502, §1553–1570, §1677–1737, §1752–1790, §1871. Early tests missed both cold echo and a path that erased the draft and shut down the mic.*
