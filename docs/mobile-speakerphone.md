# How Automation Mobile handles speakerphone echo

The hard case is when Chief and you speak at once. Engineers call that **double-talk**. The app has two jobs. It should ignore Chief coming back through the mic and keep the first syllable when you interrupt.

## Start Chief with the Action Button

In **Settings → Action Button**, swipe to **Shortcut**, tap **Choose a Shortcut**, and select **Talk to Chief of Staff**. Press and hold the button to open Chief and start listening. If you were dictating to Therapy, the app parks that draft. Pressing again while listening to Chief leaves the draft in place.

The separate **Talk to Bot** control changes behavior with the session. It can send your current draft or stop an empty listening session.

## Using it

- Leave **Interrupt by Voice** on for hands-free use. If the bot keeps cutting itself off, turn it off in Settings or the audio route menu. Tap the orb to interrupt instead. The switch applies across routes.
- Say **stop talking** to interrupt playback and stay in the conversation. **Stop listening** ends the session. A bare **stop** immediately after an interruption can also end it.
- You can leave the app for Clock or Maps during an active conversation. If a call takes the microphone or a headset disconnects, the app pauses. Resume explicitly when ready.
- The actual output matters. The phone speaker and recognized car outputs need echo protection. Headphones, Bluetooth outputs presumed to be headsets, USB audio outputs and the phone earpiece skip it. A USB mic alone does not determine where sound comes out. A generic Bluetooth speaker may look like headphones.

## Live captions

Mac and iPhone share the same caption stabilizer. A rewrite needs two matching previews before it replaces earlier words. The phone scrolls when the draft grows taller and avoids animating each word. Scribe commits and outgoing messages use the actual transcript, even when the display is holding an older spelling.

## What happens during a reply

1. **Remove the speaker signal.** The app plays the bot and captures the mic on the same AVAudioEngine. It enables Apple's voice processing and checks that it is active on the speaker route. The audio system has a copy of the sound being played and can reduce its delayed reflections in the mic. If voice processing is unavailable on speakerphone, tap interruption remains available.
2. **Keep the start of your sentence.** During playback, a local monitor keeps about 700 ms of recent mic audio. Scribe does not get a continuous feed of the bot's own voice. When a sound rises above the noise floor, the app keeps those earlier samples and buffers what follows.
3. **Check what happens when Chief gets quieter.** The app briefly lowers the bot to 30% gain. It waits for the change to reach the output, then checks at least two 64 ms mic frames. Speech must remain above a noise threshold and about 45% of the onset level. A speech classifier must also agree within one second. Otherwise the phone restores the volume. This is a heuristic. A quiet or very short interruption can be missed.
4. **Confirm speech.** Apple SoundAnalysis normally checks for speech. If it fails, a CPU implementation of WebRTC voice activity detection evaluates 20 ms frames over a 300 ms window. This detector distinguishes speech from noise. It cannot identify the speaker. On headphones we skip the volume test and echo checks but still check for speech.
5. **Check whether you want the floor.** A short, separate Scribe session transcribes the candidate while the reply continues. Jev answers two questions. Do you want to interrupt? Did you ask to hear the reply again? “Uh-huh” and “I got it” leave the reply running. “Wait, I meant Tuesday” can interrupt. “Repeat that, please” replays the same reply locally. A recognition timeout leaves the bot talking. A tap still interrupts immediately. A standalone “repeat” also works after playback.
6. **Transcribe and check for leakage.** After a confirmed interruption, Scribe gets the buffered start and live mic audio. If speech starts within five seconds of playback, the app can compare it with the words actually played. Jev estimates whether any echo is present and whether you spoke. A draft can be cleared as pure echo only with strong evidence from both Jev and the playback match. A possible repetition stays editable. Mixed speech carries a warning for the bot. The classifier cannot turn off the mic on its own.
7. **Tell the bot where playback stopped.** The app compares the audio player's position with ElevenLabs word timing. It sends a short excerpt around an estimated interruption marker with the next message. It cannot know what reached your ears. Missing or invalid timing gets a less specific report.

For example, “Yes, Andre, I-” can match “Yes, Andrey. I…” because two exact words anchor a one-letter spelling difference. “Yes, Andre, I disagree” adds a word. The app must preserve that correction.

## How to judge a change

Run a quiet speaker test, then a separate test with a second speaker saying “Wait, I meant Tuesday.” Check whether the bot stopped, whether Scribe got “Wait” and “Tuesday,” whether the app sent any bot words, and whether the next turn worked. Test a cold start and a warm session. Repeat at realistic volume, in a car, after switching apps and with each mic/output combination. Record counts and timing without logging private speech.

The DEBUG launch argument `--echo-test` replays a synthetic reply four times. `--echo-external` adds a cue for a second speaker. These tests bypass live bots. The quiet test checks the local interruption monitor and transcribes only a short tail after playback. It cannot prove the mic contained no echo during playback. The external test checks interruption detection, not recognition accuracy. The DEBUG argument `--echo-test --capture-background` instead runs a silent monitor check. Switch to Clock when the console prints `PROBE switch`.

## Research behind the design

[Apple's voice processing overview](https://developer.apple.com/videos/play/wwdc2023/10235/) describes the system audio path. The deliberate dip in Chief's volume is our experiment, separate from Apple's controls for other apps' audio.

[Apple's HomePod research](https://machinelearning.apple.com/research/optimizing-siri-on-homepod-in-far-field-settings) and [WebRTC's residual echo estimator](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/audio_processing/aec3/residual_echo_estimator.cc) show why a known playback signal helps distinguish echoes from a nearby voice. If the volume dip misses too many interruptions, compare the mic with a synchronized copy of the actual output after speed and volume changes. Test that before adding a second echo canceller.

[Google's Textual Echo Cancellation](https://research.google/pubs/textual-echo-cancellation/) uses the original text and mixed audio together to enhance speech. Our transcript check happens later and cannot restore missing audio. [Microsoft's AEC challenge](https://www.microsoft.com/en-us/research/wp-content/uploads/2022/07/0009107.pdf) measures recognition accuracy alongside echo suppression. That is why a quiet test needs a second-speaker control.
