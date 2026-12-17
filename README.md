# Automation

A background Mac app for switching apps, controlling T3 Code and driving the AJAZZ AKP03E revision 2.
Keyboard and deck events share one command queue. Shortcuts live in Swift.

## Install

Use macOS 14 or newer with the Swift toolchain. No third-party dependencies.

```sh
./local-signing.sh
swift test
./build.sh install
```

The first script creates a self-signed code-signing identity in the login
keychain. It does not add a trusted root. Keep that identity for subsequent
builds so Accessibility can recognize the app. Alternatively, skip that script
and supply your own identity with `SIGN_IDENTITY="..." ./build.sh install`.
For a disposable build use `SIGN_IDENTITY=- ./build.sh`.

Allow Automation in System Settings → Privacy & Security → Accessibility.
Choose Open at Login if desired. Click the menu bar bolt icon or reopen Automation
from Applications to show or hide the window, check permissions, change the login
setting, or quit. There is no Dock icon.

Stop any other dock driver and disable overlapping keyboard macros first.
The app opens the vendor HID interface (0300:3002, usage page FFA0). It
leaves the keyboard interface alone.

## Shortcut reference

Control-Option-Command-/ shows or hides Automation from any app.
Cmd-1 through Cmd-7 select All, Apps, AI, Controls, Snippets, Dictation, and
Recordings. Cmd-F focuses search. Try an app name, a trigger like
`;ccF`, or a modifier like `ctrl`. Escape clears a search, returns to All,
then closes the window. The search box never expands snippets.

## Voice

Put a Function API key with both Transcription and Dictation permissions in
`~/.secrets/Function.key`. Store each key as plain text in its own file
(mode 0600). Automation reads these files directly without a password manager.
Automation rereads both dictionaries at the start of each recording.
The optional `~/.secrets/Automation/Dictionary.json`
contains a JSON array of spelling hints. Telegram, Messages, WhatsApp and Signal also load
RussianMessengerDictionary.json from the same folder and enable automatic detection of
the language for both raw and polished text. Slack and other apps keep
English and the base dictionary only. Allow microphone access from the shortcut board. The standalone Aqua Voice app is unnecessary.

| Action | Keyboard | Mouse |
| --- | --- | --- |
| Tap to start or stop, hold for push-to-talk | F5 or Shift-F5 | Button 5 |
| Push-to-talk only | Hold right Command | |
| Finish and send, or Return when idle | F16 or Command-F5 | Button 4 |
| Cancel insertion and keep the transcript | Escape | |
| Paste last dictation | Control-Command-V | |
| Undo cleanup in the original field | Control-Shift-Command-V | |
| Paste last raw transcript anywhere | Control-Option-Command-V | |

On the built-in Apple keyboard and Magic Keyboard, the microphone key also
works as F5 while Automation handles voice shortcuts. The app maps the
Voice Command usage on each keyboard, preserving existing mappings and
leaving the other hardware keys alone. A custom Voice Command mapping
takes priority.

Right Command alone starts the mic immediately. At 300 ms the panel appears
and the selected provider receives audio, including the buffered opening.
Releasing or using a shortcut before 500 ms discards the recording. After
500 ms, shortcuts, clicks and focus changes preserve it. Release to finish
or press Escape to cancel insertion. If focus moved, use Control-Command-V.
The system microphone indicator may appear even
on short presses. F5 and Mouse 5 still use 300 ms to distinguish taps from holds.
Automation chooses a Studio Display first, then the built-in Mac microphone.
It never selects a Bluetooth headset or changes the system input. The silent
waveform shows the mode. Each recording stops automatically at 9 min 55 s.

Raw dictation sends English audio to the selected provider. Browsers, mail
and chat apps use the **Polished** menu. Pick Function or Aqua Voice for insertion.
Function Transcribe still runs for the raw archive and Undo Cleanup. Each service
bills its own audio. Enable **Run all for comparison** in the Polished menu to
run both polishers. The selected result can paste immediately. The other goes
to Voice history and can serve as a fallback if the first fails.

For Aqua Voice, put a key with Dictation and/or Transcription access in `~/.secrets/Aqua.key` (mode 0600).
Automation uploads a WAV after recording stops. Aqua applies the account’s
dictionary, instructions and retention settings. Local dictionary hints go
to Function. The Aqua polishing request contains only audio and language.
Avalon 2 uses the Transcription permission and gets local dictionary hints.
It uploads after release, has no live captions and can remove spoken corrections.

In **Raw**, enable **Compare Function and Aqua in Russian-enabled chats** to
save both raw transcripts in Voice history, even with raw comparison off elsewhere.
This sends an extra billable request to Aqua in those apps. Function remains the
first choice for Undo Cleanup. Pasting polished text never waits for Avalon.

Change the app lists and default in `VoiceRules`. The app sends no screen
contents. It keeps audio in memory only.

When Accessibility exposes the caret, Automation uses up to 32 UTF-16 units
of preceding text locally to add a missing space or lowercase a common
sentence starter. It skips selections and recognized terminals. The archive
keeps the original transcript. The VoiceTiming category in the macOS
unified log records elapsed times for input, audio, network and insertion.
It excludes field contents, clipboard values and transcripts. Caret movement
is an insertion estimate, not a measurement of screen rendering.

Open **Dictation** (Command-6) to search the latest 100 dictations on this Mac,
copy a transcript, or open the archive folder. Paired transcripts highlight
changed words. All shows the dictation shortcuts without private history.

Recording stops at 9:55 to leave five seconds before the providers’ ten-minute
limit. The centered meter counts down from 15 seconds in amber and turns red
for the last five. Reduce Motion disables the pulse.

Escape immediately hides the panel. The providers finish and Automation appends
the raw text and any polished result to `~/Personal/Dictation/YYYY/<hostname>-YYYYMMDD.txt`.
Entries use `[HH:mm]` in local time. These are private plain text files with no automatic deletion. After a
restart, Paste Last recovers raw text from the log. If the app loses focus
or cannot verify the field, use ⌃⌘V. Paste Last and Paste Last Raw work even
when the app exposes no text field. They still check the front window,
secure input and any known focused control, and never press Return.
Undo cleanup requires the
original text and a field that supports Accessibility selection. If it
cannot verify the text, use Paste Last Raw instead.

### Raw dictation

Choose **Zoom**, **ElevenLabs**, **Function** or **Aqua Avalon 2** in the Raw menu. Changes
apply to the next recording. Keep the Function key installed for polished
apps. ElevenLabs Scribe v3 Live uses `no_verbatim=true` and reads
`~/.secrets/ElevenLabs.key`. Zoom Scribe English Pro reads `~/.secrets/Zoom.key`
when opening its connection. Keep any backup in your password manager up to date
when rotating keys.

The transcript menu applies to the next recording with Zoom as the primary provider.
**Split Transcript** keeps the compact waveform centered and shows just the
text at bottom right. Both windows share the same bottom edge. **Hide Transcript** keeps just the centered waveform.
Scroll over a full transcript to reread earlier speech. Scroll to the bottom
to follow new words again. Clicks pass through. Only final text reaches the
clipboard and archive.

**Run all for comparison** is off by default. Enabling it sends raw audio
and dictionary hints to all four services, which can each bill for usage.
Automation pastes the selected result as soon as it arrives. If it returns
no text, another successful result can be used. The archive groups results
under one timestamp. Raw and polished comparison settings are independent.

## Meeting recordings

Press **Control-Option-Command-R** to start a meeting recording and
**Control-Option-Command-S** to stop (non-toggle shortcuts to prevent accidents).
Dictation keeps working while a meeting recording is active.

- **Two-track capture:** Microphone (`VoiceMicrophone.preferred`) and all system
  audio (macOS 14.2+ Core Audio Process Tap, `NSAudioCaptureUsageDescription`,
  no Screen Recording permission needed) stage crash-safe 16 kHz mono Int16 PCM
  under `~/Library/Application Support/Automation/Live/<id>/` and finalize into
  verified lossless FLAC files under
  `~/Transient/MeetingRecordings/YYYY/YYYY-MM-DD-HHmmss/` alongside `metadata.json`.
- **Status icons:** The permanent menu bar icon toggles the main window on click.
  A second dynamic meeting status icon appears only when a meeting is detected
  (`Not recording`), recording (`Nm` red dot), proposing stop 15 s after a
  detected meeting ends (`Stop? Nm`, never auto-stopping), or processing.
- **Transcription & T3 MCP:** On stop, Automation runs parallel ElevenLabs
  Scribe v3 batch requests (`no_verbatim=true`; mic labeled `Andrey`, remote
  diarized as `Remote 1/2/…`) to produce `transcript.md`, then launches a new
  T3 Code thread (`Meeting YYYY-MM-DD`, Gemini 4 Neon high) via T3's local
  Streamable HTTP MCP endpoint (`OAuth2 PKCE`, Keychain bearer) to run the
  LifeBase `ingest-meeting` skill.
- **Recordings tab (Command-7):** Browse the latest 100 recordings directly from
  disk (`Summary`, `Files` with Reveal/Open, and `Transcript`), trigger retries,
  or connect to T3 MCP.

## Music and Workflowy

Hold Control-Option-Command and press L to favorite the current track,
D to dislike it, N to clear both flags, or P to show the song and artist.
Automation talks to Music directly and shows the result in a small panel.
macOS may ask for permission to control Music on first use.

Only the Workflowy desktop app receives Control-D (done), S (task),
X (delete), E (expand) and C (collapse). The browser keeps its usual keys.

## Editing snippets

Edit the grouped arrays in `Sources/Automation/Snippets.swift` and run
`./build.sh install`. For example, add one line to the symbols array.

```swift
.init(";wave", "Wave", "👋"),
```

Triggers are case-sensitive. A Swift entry normally requires a word
boundary. Add `boundary: false` to match inside words. Date templates
use ICU patterns, for example `%ICUDateTime%yyyy-MM-dd%`.

Private text lives in two optional UTF-8 files under
`~/.secrets/Automation/Snippets/`. Move existing Coding.json and Forms.json here
when upgrading. Automation uses macOS FSEvents to refresh expansion and the shortcut board on save. Invalid JSON keeps the last valid entries until the next valid edit.
Deleting a file clears its snippets. Keep directories at mode 700 and files at 600.

- `Coding.json` contains an array of records. Example below. Set
  `"wordOnly": true` to require a word boundary.
- `Forms.json` maps triggers to plain text. Use the keys from `formLabels`
  in Swift. The reference window receives only labels and triggers.
  Anyone with access to the file can read the values.

```json
[
  {"trigger": "aademo", "name": "Explain", "text": "Explain the change."}
]
```

```json
{"eemm": "me@example.com", "eedm": "me+%ICUDateTime%yyMMdd%@example.com"}
```

A single escaped tab (`\t`) separates two fields. A form's second value
is typed only if the same app has focused a secure password field.
The matcher keeps only possible trigger prefixes, resets on clicks or
app changes, and skips secure input. It leaves the clipboard alone.

## App switching

Global shortcuts use Option, sometimes with Shift or Control. Reopen
Automation and select Apps to see the list. Search for “Switch back”
to see which apps return to the previous visible app on a second press.
Other bindings hide the active app. The app uses macOS activation history,
including switches made with the mouse and Cmd-Tab.

Edit the bindings in `AppSwitcher.swift`. The reference window reads the same
table. A missing app appears as “Not installed”. The X shortcut looks for
the Safari web app at `~/Applications/X.app`.

## T3 Code and AJAZZ

Focus the T3 message box. Keep the target models in Favorites and leave
the default Cmd-Shift-M picker shortcut and Cmd-1 through Cmd-9 jumps enabled.
Automation reads the displayed jump keys each time. Model changes leave
reasoning effort to T3.

| Key | Action |
| --- | --- |
| Ctrl-A / S | GPT-6.3 Astra / GPT-6.2 Sol |
| Ctrl-B / O | Claude Fable 5.2 / Opus 5.5 |
| Ctrl-E | Gemini 4 Neon |
| Ctrl-G / Ctrl-Shift-G | Grok 4.6 / Grok 4.7 with Fast enabled |
| Ctrl-L / M / H / X | Low / Medium / High / Extra High |
| Ctrl-, / Ctrl-. | One effort step down / up, stopping at either end |
| Ctrl-N / J / U | Standard / Fast / Ultrafast where supported |
| Ctrl-F | Standard to fastest available, any faster tier to Standard |

| AJAZZ | Left | Center | Right |
| --- | --- | --- | --- |
| Top row | Astra | Fable | Neon |
| Bottom row | Sol | Opus | Grok 4.6 |
| Knob turn | Effort | System volume | Speed |
| Knob press | Medium | Play or pause | Same as Ctrl-F |
| Round buttons | Previous track | Mute | Next track |

Media controls work across apps. T3 controls require a focused composer.
The app uses T3's accessible picker, so a brief popup is normal. It never
types a command into the draft or presses Return or Escape.

## Bluetooth foot pedals

Set the Bluetooth Music Pedal to Page Up / Page Down mode. Automation maps
the left pedal to F16 (Send) and the right to F5 (Dictate). It targets only the
Bluetooth keyboard service with the matching product name and IDs 04e8:7021.
It leaves Page Up and Page Down on other keyboards alone.

IOKit reports existing services on startup and new ones on reconnect.
Automation also reapplies the mapping on wake. Each write goes to that
service alone and is checked by reading back UserKeyMapping. The app
does not change the pedal firmware. Disable any older login or Shortcuts
automation that sets the same mapping.

With the app running and the pedal connected, run
`CHECK_PEDALS=1 swift test --filter PedalTests` to verify the live mapping.

## Displays

The app reads the local TalkingDuck MCP tool `get_usage_limits` on
`http://127.0.0.1:42389/mcp` every 30 seconds. It never requests provider
credentials. Each bar shows the remaining weekly allowance. The white tick
shows the fraction of the week left until reset. If the bar extends past the
tick, usage is below a steady weekly pace.

Astra and Sol share Codex's allowance. Fable uses its separate window.
Opus shows Claude's shared all-model allowance. A dash means the reading
is missing, expired, or over ten minutes old. Controls still work without
TalkingDuck.

## Maintenance

- Update names in `T3Command.swift` when favorites change.
- Edit `Keyboard.swift` for key codes and `main.swift` for deck actions.
- Check device and command results with
  `log stream --predicate 'subsystem == "com.andreyvit.Automation"'`.
- See `DeckProtocol.swift` for the protocol references and hardware revision.

## Global agent skills

Automation links each immediate child directory of `~/env/skills/` that contains
`SKILL.md` into both `~/.agents/skills/` and `~/.claude/skills/`. A skill can
itself be a symlink. To add an extra collection, symlink its directory into
`~/env/skills.d/`. Relative targets work. Broken links are skipped until their
targets appear. Discovery stops after one level.

The primary folder wins name collisions. Extra collections follow in ascending
link-name order. Console logs collisions under subsystem `com.andreyvit.Automation`,
category `Skills`. Existing equivalent links stay in place. Only same-name links
pointing directly through the absolute `~/env/skills/<name>` or
`~/env/skills.d/<collection>/<name>` paths are managed. Removing a collection
cleans up those links even after a restart. Unrelated entries, hidden names
and Claude's `synced` folder are left alone.

Automation reconciles at launch on a background queue. Native FSEvents then
reports changes to the source directories and resolved targets. Missing
directories are watched through their nearest existing ancestor. There is no
scheduled scan. Destination-only edits are checked at the next source event
or app launch. Agent apps may cache their own skill lists.
