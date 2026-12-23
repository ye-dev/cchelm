# CCHelm

A macOS menu bar app that lists every running [Claude Code](https://claude.com/claude-code) session on your Mac, grouped by VS Code window. Click a session to bring its window to the front and open its Claude tab. A count next to the wheel shows how many sessions are waiting on you, and you get a notification when one starts waiting.

![app icon](icon.png)

## What it shows

- One group per VS Code window, plus **Terminal** (Terminal.app) and **Other** (anything else). Window groups with a waiting session come first; Terminal and Other are always last.
- Each session: `●` busy, `◆` waiting (with the reason and how long it has waited), `○` idle. Hover for the full path.
- Click a session to raise its window. For the Claude extension panel, the session's tab is selected too. For Terminal.app, the matching tab is selected.
- Click a window group's header to raise that window. Headers of groups with no matched window (and Terminal, Other) do nothing.
- If CCHelm can't confirm the right window, it beeps instead of guessing. It never opens or launches a VS Code window.

## Requirements

- macOS 13 or later, Apple Silicon or Intel.
- [Claude Code](https://claude.com/claude-code) with `claude agents --json`, installed in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin` or `/bin`.
- Visual Studio Code (stable; Insiders sessions show under Other) and/or Terminal.app.
- To build: Xcode command line tools (`swiftc`). Full Xcode adds `actool` for the asset-catalog icon; without it, the build skips that step.

## Build and run

```sh
./build.sh && open CCHelm.app
```

`build.sh` compiles the single source file into a universal `CCHelm.app` and draws the app icon. It signs the app with a code-signing identity named `CCHelm Local Signing` if your keychain has one. Otherwise it signs ad-hoc, and macOS will ask for Accessibility again after every rebuild. Any stable self-signed code-signing certificate with that name avoids this.

Checks that don't need clicking:

```sh
CCHelm.app/Contents/MacOS/CCHelm --test   # built-in assertions; prints "ok"
CCHelm.app/Contents/MacOS/CCHelm --list   # the menu as text, plus the window each click would raise
```

## Permissions

| Permission | Used for | Without it |
|---|---|---|
| Accessibility | Reading VS Code window titles and raising windows | VS Code clicks beep; the menu shows "Grant Accessibility…" |
| Automation (Terminal) | Selecting the Terminal tab | Terminal clicks beep |
| Notifications | Alerts when a session starts waiting | No alerts; the count still works |

Turn on **Start at Login** from the menu to keep it running.

## Copying it to another Mac

The app isn't notarized, so Gatekeeper blocks a copied `CCHelm.app` the first time. Open it from System Settings → Privacy & Security → **Open Anyway**, or run `xattr -dr com.apple.quarantine CCHelm.app`.

## Known limits

- Two open windows with the same name (same folder or workspace file name) can't be told apart; clicks beep.
- A custom VS Code `window.title` setting breaks window matching.
- A window opened in the last few seconds may not be found until VS Code saves its state.
- Windows on another Space or in full screen may not be reachable.
- You can't answer Claude from the menu.

## License

MIT
