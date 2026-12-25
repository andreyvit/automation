# Automation Mobile voice guide

## Three voice modes

- **Stopped** — The mic is off. New messages appear silently. Tap **▶ Play** to hear them or tap the big bottom button to talk.
- **Play** — The mic stays off. The phone reads new updates and replies aloud, even after the first answer. Tap the big button to start listening. If the phone is speaking, this also interrupts playback.
- **Listening** — The mic is on. Tap the big button with a draft to send it and keep talking. Hold to pause with or without a draft. The app keeps any unsent words.

While the app is in front, only the selected chat updates live. You can start a conversation on another device and hear new replies here. When you switch chats or return to the app, missed messages appear silently. **Replay** reads the latest assistant message. **Previous** reads the one before it.

## Links and copyable values

**Build 11.** The phone reads a link’s name when it’s part of a sentence and skips the address. Links and codes grouped at the end of a reply stay silent, even in a list or on Replay. Tap a link to open it or a value like `AB123` to copy it.

## What the big button does

To stop, swipe left on **Stop**. The big button never stops the session. While the phone speaks, tap it to interrupt and talk. Holding it has no separate action during playback.

The agent can be working while the phone listens. Look at the small key in the top right of the big button. Its label says what tapping it will **do**. If it says **Mic off**, the mic is currently on.

| What you see | What the phone does | Tap the big button | Hold for 0.6 seconds |
| --- | --- | --- | --- |
| Tap to talk | Stopped. No listening or automatic speech. | Start with the selected agent | — |
| Play · Mic off | Reads new messages aloud. | Turn on the mic | — |
| Listening, empty | Listens. The waveform measures sound level, including road noise. | Keep listening | Pause |
| Listening, with text | Keeps your draft and checks when you finish. | Send now and keep listening | Pause and keep the draft |
| Holding | Therapy is giving you more time. The mic stays on. | Send now | Pause and keep the draft |
| Sending… | Brief countdown before automatic send. New words cancel it. | Send now | — |
| Working or Queued | Normally listens for a follow-up. You can just speak. | Focus on dictation or turn the mic back on | — |
| Speaking | Plays an update or answer. In Listening mode with voice interruption enabled, it checks for an intentional interruption. | Cut playback short and listen | — |
| Paused | Mic off. The draft stays with this agent. | Resume | Discard the saved draft if present |
| Undo available | You have five seconds to undo a paused discard. | Restore the draft, still paused. Tap again to resume. | — |
| Needs you in T3 | The agent needs input or approval. | Open the thread in T3 | — |
| Offline or Request failed | Keeps unsent text. | Retry the connection and any pending send | — |

The **send beep** means the app has started sending. You can start your next message. **Sending…** means the app is waiting for confirmation. Only **✓ Sent** means the server accepted the message. If sending fails, you hear an error and the app keeps your draft. Retrying skips the send beep.

You hear a soft tick five seconds after the beep and every five seconds after that, even if confirmation takes longer. Ticks stop when you start your next message or the agent needs approval. A tick does not confirm network connectivity.

A dash means no separate hold action. The mic pauses after 20 minutes of inactivity and keeps your draft. Play has no idle timeout. Keep the app open to hear new replies. If the app says **Tap to review**, the first tap reveals uncertain speech for review.

## How to turn off the mic

- **Send once** sends the draft once and enters Play. You keep hearing new messages until you swipe **Stop** left.
- **Mic off** enters Play without sending anything. While Working or Queued, **Mic on** resumes listening.
- **Stop** ends listening and playback immediately. Drag left from Stop until it fires. Release short to cancel. The app keeps your draft. Submitted work continues and late answers appear silently.

**Clear** is different. Swipe right from Clear to discard only the current unsent dictation. During listening this is immediate, with no undo. While paused you have five seconds to undo. Neither action deletes chat history.

## How to hand over the floor

Say “Check my calendar. Over.” Leave a short pause. “That’s it, over”, “Send it”, “Go ahead and send that”, “Приём” and “Отправляй” can also hand over the floor. Jev uses context to distinguish these from “Don’t send it” or a request to send something else later. You don’t need a special word. Tap the big button if you want to send immediately.

| Agents | When the app checks | What counts as finished |
| --- | --- | --- |
| Chief, BH, Automation | After 1.2 seconds without a transcript change | A complete request, question, answer or clear handoff. Background context alone may wait. |
| Therapy | After 2.5 seconds | A direct question or explicit handoff. Reflection alone can continue. After eight seconds you may see Holding. |

For a separate closing phrase like “Go ahead”, “Send it” or “Давай”, the app checks after 0.85 seconds of stable text outside playback and echo checks. New speech can still cancel the send during grace. Jev still checks “Send it” in context.

The app handles clear closing phrases locally. Jev judges ambiguous wording, including missing punctuation. “Think it over,” quoted examples and a bare “over” with no message are not radio commands. A send decision starts a 0.6-second grace period. Recognition, Jev and network time can add delay.

After the agent asks a question, a short answer such as “Oh, yes. Absolutely. Over.” can go straight to the 0.6-second send countdown. This shortcut applies only within 90 seconds of a question played in the same chat. Keep talking to cancel the countdown. Without a recent question, the app still checks whether you are talking to the agent.

A sound spike can postpone the check once per unchanged draft so the recognizer has time to catch up. Repeated spikes alone cannot keep resetting it. New recognized words or corrections restart the check. Noise that produces actual transcript changes can still delay sending.

## Switching and shortcuts

Slide two fingers up or down, then release on the agent you want. Double-tap with two fingers to return to the previous agent. Each agent keeps a separate draft. Switching does not send it.

A glowing dot means the agent has an unread reply. A hollow ring means you’re caught up. The checkmark shows the selected agent. Sliding over a name leaves its reply unread until you select it.

The **Talk to Bot** Action Button shortcut starts the configured default agent when stopped. During a session it stays with the current agent. It sends a visible listening draft, stops empty listening, interrupts speech, resumes from pause or returns to listening while work is pending. Use the on-screen Undo to restore a discarded draft.

Say **“What can I say?”** or **“Voice commands”** to open the searchable command list. “Что я могу сказать?” and “Голосовые команды” also work. Search for a spoken phrase in English or Russian, or a word from the English description.

The next version moves **What can I say?** from Settings to the voice screen. It explains each action in English and shows examples in both languages.

- **“Switch to Automation”**, **“Switch to Chief”**, **“Switch to Therapy”** or **“Switch to Bubblehouse”** parks the current draft. The phone announces the new agent. In Russian, try “Переключись на терапию”.
- To clear unsent speech, pause, say **“Clear draft”** or **“Отмени диктовку”**, then pause again. For a command in the same segment as your notes, use a separate sentence, **“Voice command, clear draft.”** This clears the entire unsent draft immediately. You stay listening.

The phone recognizes exact phrases first. For short variations it asks Jev whether you meant to switch to one of the configured agents or clear the unsent dictation. For example, “switched automation” can mean “switch to Automation.” The app waits for confirmed words before it acts. A switch parks earlier text. Clearing requires stronger evidence. For a long draft, pause before giving the clear command as a separate utterance. Other controls still use the listed phrases.

## Audio choices

The app picks the best available mic and output when it launches and after 10 minutes without a voice session. Play counts as a session, even between replies. With AirPods, you normally hear replies in the AirPods and speak into the iPhone. A USB mic takes priority over the iPhone mic. Wired headphones take priority over AirPods.

Tap the route label or drag up and release over a choice. Your choice is temporary. If you connect a better mic, only the mic changes. If you plug in headphones, only the output changes. If a device disconnects, the app replaces only the side you lost, or both if you used it for both.

The label shows what iOS actually uses. If iOS won’t pair the mic and output you want, open Audio settings, choose the output in the system picker, then choose the mic. During a session, the app tries to play a short cue through the old output before switching. You may miss it if the device has already disconnected.

In **Settings → Previews**, open **Sounds & Haptics** to try the cues. Open **Wake-up Alarm** and tap **Ring Test Alarm in 15 Seconds** to test the Lock Screen. The alarm rings once on this iPhone, even in Silent Mode or Focus. It sends no page and acknowledges none.
