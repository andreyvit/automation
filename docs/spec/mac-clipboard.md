# Find copied text and fill several fields

[Mac overview](mac.md) · [Window controls](mac-controls.md)

## MAC-07 · Keep a searchable history

**User · Mac §2137, 2211, 2318.** Keep plain text indefinitely on the Mac. No expiry or automatic trimming. Cap each clip at 128 KiB so a file can fit without retaining a huge spreadsheet. Ignore system-marked private copies. A password manager can copy on click, so watching the Copy shortcut is insufficient. Reject guesses based on how random the text looks or which app is active. A browser token may be exactly what the user needs again.

**Current · Mac §2408.** Enable history on first use and allow clipboard access. A second copy of identical text moves it to the top. Skip files, blank text, private, temporary and generated copies, password-manager markers and text above 131,072 bytes when encoded as UTF-8. Explain an oversized skip. Internal dictation pastes and restores stay out of history. **Unmarked secrets can be saved.** Delete permanently from the row menu or press ⌃⌫ twice within two seconds. Remove the searchable copy too. Leave the live clipboard untouched.

**Open · Mac §2137.** History on a replacement Mac and iPhone access are future wishes. Neither follows from syncing snippets.

## MAC-08 · Paste one item

**User · Mac §2206–2255, 2287–2318.** ⌃V should feel like a small picker with the latest item already selected. Type a few characters, select the first match automatically, then press Return to paste back into the original app. Support keyboard-only navigation. Drop number shortcuts for inserting rows. They clash with search and tab switching and are awkward without a number row.

**Current · Mac §2408.** Use calm multiline rows, a small source icon, time and a larger preview. Omit a separate app-name line, green status dots, counts and repeated hints. A wrong layout still works, for example ghbdtn finds привет. Use arrows to move, click or Return to paste verbatim, ⌘C to copy. Pasting promotes that item and puts it on ⌘V. Click away, press ⌃V again or clear search and press Esc to close.

**User · Mac §2318.** For two fields, copy A then B. ⌘V pastes B. ⌃⇧V immediately pastes A and promotes it. Reserve that global shortcut for this frequent case.

## MAC-09 · Paste a sequence without losing your place

**User · Mac §2137, 2255, 2318.** Start a stack inside Clipboard. Prefer oldest first. Keep past entries visible and reversible. A mistaken paste must not consume an item forever. Preserve history order while advancing.

**Current · Mac §2408 and PasteStackTests.** Copy A, B and C. Open ⌃V, select A and press ⌘Return. A goes into the current field. B is ready on ⌘V, then C, even after switching apps. The top indicator shows done, next and queued. Undo or a completed dot queues a clip again. It cannot remove text from the wrong field.

- Shift with arrows or click selects a range. Tab reverses it. Return starts it. ⌘⇧Return or ⌥Return pastes the range together, one item per line.
- Close, copy something new or leave the stack idle to end it. Current timing allows four seconds after the final paste to rewind and ten minutes while idle.

Evidence includes ClipboardMonitor, ClipboardStore, ClipboardView, PasteboardCoordinator and PasteStackController. Timing and presentation can change without changing the sequence.
