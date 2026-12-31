# Automation on Mac

Automation lets you control the app in front of you, dictate into it, recall copied text and record calls. It also connects authorized agents to Apple apps. The Mac works independently of the phone.

| I want to… | Start here |
| --- | --- |
| Find a shortcut, switch apps, expand text or use a keypad | [Controls and devices](mac-controls.md) |
| Find copied text or fill several fields | [Clipboard and Paste Stack](mac-clipboard.md) |
| Speak, send, check a transcript or recover lost text | [Dictation](mac-dictation.md) |
| Join a call, understand automatic recording or recover a meeting | [Meetings](mac-meetings.md) |
| Use Apple data from an agent, share skills or receive Health days | [Connected workflows](mac-connected.md) |

**Before using it** — A detected call can start recording after **60 seconds without a click**. Recording captures other system sounds too. A calendar reminder alone never starts capture. Clipboard history requires opt-in and has no expiry. Cancelling dictation still saves text.

## How to read these pages

The IDs stay with the behavior if the page moves. References use the source names in the [spec index](README.md) and message positions. Mac covers the desktop conversation, Voice covers the separate recording discussion, and Mobile covers phone handoffs. The review date is 25 Dec 2026.

- **User** marks a direct choice. **Relayed** marks an instruction attributed to the user by another agent.
- **Current** describes the behavior found in this checkout. It includes choices made by implementers. It makes no promise about which build, permissions or services a particular Mac has.
- **Open** identifies an unconfirmed outcome or undecided request. Earlier alternatives explain why the choice changed.

Preserve the user's results, safeguards and familiar gestures. Current layouts, provider versions, internal formats and timing details can change unless the user specifically chose them or another system depends on them. Each page names the relevant code or tests for comparison.

## MAC-01 · Stay available without taking over

**User · Mac §297, 424, 489, 1909–1929.** Replace the keyboard macros in actual use, gradually. Keep common actions one press away. A personal set of editable bindings is enough. Skip a general macro editor. React to changes and stop work when it serves no purpose. A hidden date preview need not tick. A disconnected keypad needs no updates.

**Current · Voice §107, 370, 414 · Mac §1955, 2408.** The first idea of no interface or status icon gave way to a searchable window and permanent menu bar bolt. There is no Dock icon. A second indicator appears for calls. Reopening the app or clicking the bolt toggles the window. Right-click for Clipboard, Recordings, Keep Awake or Quit. The window menu offers Open at Login, permissions and Quit. Global keys need Accessibility. Ask separately for microphone, system audio, clipboard and Apple data access as needed. Show problems where the user can act on them.

**Keep Awake · User · Andrey’s voice request, 31 Dec 2026 · Live and enabled on Acrux (`2f88550`).** Use the footer switch or right-click the bolt to keep the display and Mac awake while idle. Automation uses one `PreventUserIdleDisplaySleep` assertion on AC or battery. Each Mac remembers its own choice across restarts. It starts off by default. Keep Awake cannot unlock a locked Mac or prevent manual lock or sleep when you close the lid.

On 31 Dec 2026, `pmset -g assertions` showed “Automation Keep Awake” under Automation’s live PID 38392 on Acrux. Open at Login was enabled. Still pending: an unattended idle-lock test of at least 10 minutes, deployment to Flame and verification after unlocking Flame.

Evidence in the Mac app includes Setup, StatusBarController, KeepAwakeTests and PanelTests. The root setup guide covers installation. For call behavior use [Meetings](mac-meetings.md), which includes later decisions than the original setup guide.
