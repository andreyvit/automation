# Automation

A small background Mac app for T3 Code and the AJAZZ AKP03E revision 2.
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
Choose Open at Login if desired. Reopen Automation from Applications to see
status, change the login setting, or quit. There is no Dock or menu bar icon.

Stop any other dock driver and disable overlapping keyboard macros first.
The app opens the vendor HID interface (0300:3002, usage page FFA0). It
leaves the keyboard interface alone.

## Controls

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
