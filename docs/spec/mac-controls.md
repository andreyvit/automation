# Find a control and act without leaving your work

[Mac overview](mac.md) · [Clipboard](mac-clipboard.md) · [Dictation](mac-dictation.md)

## MAC-02 · One searchable window

**User · Mac §424, 489, 787, 1048, 2206, 2276–2320 · Voice §7.** A long single column was too slow to scan. Use one quick, movable, resizable window. Search gets the keys while the underlying app remains active. The initially requested separate clipboard picker became a compact view of this window. Keep the other tabs roomier. Opening Clipboard from a full-size workspace should still produce a centered overlay.

**Current · Mac §2408.** ⌃⌥⌘/ toggles the last tab. ⌃V opens Clipboard. ⌘F focuses search. Search by app, trigger or modifier such as ctrl. Esc clears a query, then closes. Typing here neither expands snippets nor changes the T3 draft. Letter shortcuts work across keyboard layouts. ⌘1 through ⌘5 also switch tabs.

| Tab | Key | What to show |
| --- | --- | --- |
| Controls | ⌘K | Multi-column app switches first, then app, clipboard and recording controls, AI model, effort and speed, pedals and keypad |
| Snippets | ⌘S | Grouped triggers, labels and safe previews |
| Dictation | ⌘D | Shortcuts, settings immediately below, then searchable history |
| Recordings | ⌘R | Recent meetings and processing state |
| Clipboard | ⌘B | Recent text, search and preview |

Include the shortcuts for the window itself. Drop the old All, Apps and AI tabs, tab counts, legend and crowded footer. Put occasional actions in the menu. Keep reopening fast even with extensive history. **Open · Mac §2302, 2318.** Search-only snippets and notes were ideas.

## MAC-03 · Switch, hide or return

**User · Mac §424, 437.** Follow enabled Keyboard Maestro bindings. Ignore disabled entries and the older title-prefix experiment. A repeat press either hides the current app or returns to the last visible app. For example, switch from an editor to Safari and press ⌥A again. The editor returns and Safari stays visible. Respect switches made by mouse and ⌘Tab too.

**Current · Mac §451, 456.** Safari and cmux switch back. The rest hide on repeat. Mark missing apps as unavailable. Keep the reference and actions in sync.

| Modifier | Keys and destinations |
| --- | --- |
| ⌥ | A Safari, B Grok Bot, E Sublime Text, F Finder, G Sublime Merge, H Mail, I Music, J T3 Code, K Slack, L Calendar |
| ⌥ | P 1Password, Q Chrome, R Unforgetful, S Zed, U Ulysses, W Workflowy, X web app, Z Telegram, period Heynote, Space cmux |
| ⇧⌥ | J Claude, M Messages, N Notes, P Paw, Z Zoom |
| ⌃⌥ | J ChatGPT |

## MAC-04 · Expand text and control apps

**User · Mac §489, 559–562, 657, 1595, 1809–1854.** Preserve familiar triggers, case and word boundaries. Group date/time, forms, AI coding, commits and symbols. Make common entries easy to edit. Keep personal values out of public settings. Repeated password-manager prompts after rebuilds led to private text files.

**Current · Mac §553, 596, 751, 1851–1868, 1955.** A date trigger expands with today's date. A coding trigger can insert a saved instruction. Built-ins usually require a word boundary and a rebuild to change. Private coding and form entries reload on save across synced Macs. An invalid edit keeps the last good set. Deleting the file removes its entries. Show form labels and triggers only. Reset matching on click or app change, skip secure input and preserve the clipboard. For a two-field form, supply the second value only after the same app focuses a verified secure field.

- In Workflowy desktop only, ⌃D completes, ⌃S makes a task, ⌃X deletes, ⌃E expands and ⌃C collapses. Browsers keep their bindings.
- Control Music directly, replacing the earlier Shortcuts dependency. With ⌃⌥⌘, L favorites, D dislikes, N clears both and P shows song and artist. Give compact feedback.

## MAC-05 · Change T3 settings without touching the draft

**User · Mac §2–110, 112, 179–183, 196–297, 1974, 2785, 3121–3129.** Earlier Codex macros could stall in a picker after an update. With the T3 composer focused, keyboard and keypad must perform the same actions, including rapid repeats and selecting the current value. Close the picker and return focus. Never type a command into the draft or submit it. Leave remembered effort to T3. Forced per-model effort was rejected.

**Current · Mac §398, 422, 1992, 2110, 2842, 3149.** T3 needs the model in Favorites and its picker and jump shortcuts available. Match the requested favorite even if the order changes. A missing model on a remote host may be expected. Report an unsupported choice rather than selecting a different one.

| Keys | Result |
| --- | --- |
| ⌃A / S | Astra / Sol |
| ⌃O / B | Opus 5.6 / Fable 5.2 |
| ⌃E | Neon, including the Gemini 4 Neon name |
| ⌃G / ⇧⌃G | Grok 4.6 / Grok 4.7 with Fast |
| ⌃L / M / H / X | Low / Medium / High / Extra High |
| ⌃comma / period | Step down / up. Stop at the ends even when the list runs backwards |
| ⌃N / J / U | Standard / Fast / Ultrafast where offered |
| ⌃F | Standard to fastest available. Any faster tier back to Standard |

## MAC-06 · Work by touch

**User · Mac §297, 458, 473, 1382–1409, 3126.** Location matters more than lettering. Put frequent choices on top. Opus and Fable swapped places. Use system volume. Keep the wheel click available for native actions such as closing tabs. **Relayed · Mac §1578.** Clear the background logo temporarily without altering firmware.

**Current · Mac §422, 487, 1408, 1593, 1992, 3149.** AJAZZ AKP03E revision 2 has these assignments. Media actions work across apps. The middle effort preset and round buttons were implementation choices.

| Control | Left | Center | Right |
| --- | --- | --- | --- |
| Top tiles | Astra | Opus | Neon |
| Lower tiles | Sol | Fable | Grok 4.6 |
| Turn | Effort | System volume | Speed |
| Press | Medium | Play/pause | Same as ⌃F |
| Round keys | Previous | Mute | Next |

Show remaining weekly allowance and time left until reset. A bar past the tick means usage is below steady pace. Astra and Sol share a reading. Fable has its own window and Opus uses the shared Claude allowance. Missing, expired or over-ten-minute-old TalkingDuck data gives a dash. Controls keep working. Refresh while connected only.

Map the supported Bluetooth pedal in Page Up/Down mode at launch, reconnect and wake. Verify the mapping. Leave other keyboards alone. Left sends, right dictates. Mouse 4 sends and Mouse 5 dictates, reversing the first trial. See [Dictation](mac-dictation.md).

Evidence includes ShortcutCatalog, AppSwitcher, AppCommands, Snippets, T3Command, Panels, Pedals and the corresponding switcher, snippet, T3 and deck tests.
