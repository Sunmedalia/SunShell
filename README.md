# SunShell

<img src="Assets/SunShellIcon.png" alt="SunShell icon" width="128" />

SunShell is a native macOS workspace for local shells and SSH tasks. Its unit of work is not a connection: it is a **recoverable task context** containing terminal panes, directory intent, SFTP location, snippets, notes, and inspector state.

> Status: **v1.0.3 developer preview**. SunShell combines a compact native macOS workspace with six paired interface-and-terminal themes, edge-snapping tab/pane composition, output-only recording, OpenSSH/Citadel sessions, and an optional privacy-first AI assistant.

SunShell opens on a local management console rather than immediately starting terminals. The console manages
workspaces, grouped/tagged connections, and reusable references to SSH private keys. Opening a workspace starts
only that workspace's restore flow; returning to the console leaves already-open terminal runtimes running.

## Requirements

- macOS 14 or newer
- Swift 6
- Full Xcode installation for creating a signed `.app`, UI tests, and notarization

## Run

Open `Package.swift` with Xcode and run the `SunShell` executable scheme, or:

```bash
swift run SunShell
```

Create and ad-hoc sign a launchable local app bundle:

```bash
make app
open dist/SunShell.app
```

`make app` produces an optimized release bundle. Use `make debug-app` when attaching a debugger.

Run core tests without building the app target:

```bash
swift test
```

Build-check the Intel target from Apple Silicon:

```bash
swift build --triple x86_64-apple-macosx14.0
```

SunShell is intentionally not sandboxed because a general-purpose terminal must be able to launch user tools. macOS may still ask for access when shell startup files reference external or network volumes; the app bundle includes the corresponding privacy descriptions.

## Architecture

```mermaid
flowchart LR
    UI[SwiftUI workspace shell] --> Core[TaskShellCore]
    UI --> Term[SwiftTerm AppKit TerminalView]
    UI --> Theme[SunShell theme registry]
    UI --> AI[Explicit-context AI assistant]
    AI --> Responses[OpenAI Responses API]
    AI --> Compatible[Chat Completions / Ollama]
    Core --> Store[Versioned JSON snapshots]
    Core --> Cast[Output-only asciinema recordings]
    Core --> Vault[Encrypted local credential vault]
    Core --> Boundary[SSHTransport]
    Boundary --> OpenSSH[/usr/bin/ssh in PTY]
    Boundary --> Citadel[Citadel adapter]
    Citadel --> NIOSSH[SwiftNIO SSH]
```

- `TaskShellCore`: dependency-free domain models, schema-v8 migrations, asciinema recording/catalog services, recursive pane/template cloning, safe shell/SFTP quoting, persistence, AES-GCM credential vault, authenticated AskPass broker, SSH config import, and transport protocols.
- `TaskShellApp`: SwiftUI navigation/inspector, recording library and playback, connection management and credential/host-key prompts, OpenSSH SFTP/forwarding managers, and AppKit-hosted stable SwiftTerm local/OpenSSH/Citadel runtimes.
- The optional AI inspector supports multiple OpenAI-compatible providers. It sends only explicitly attached terminal selections, notes, or UTF-8 text files; generated commands are inserted without Return and never execute automatically.
- Six SunShell themes control the interface and every terminal's background, foreground, cursor, selection, and ANSI palette. Theme changes are applied to existing SwiftTerm views without replacing their PTY or scrollback.
- `SunShellAskPass`: small bundled helper that routes typed OpenSSH prompts over a protected per-process Unix socket.
- `TaskShellCitadel`: the only target allowed to know Citadel APIs; it implements pooled managed authentication, TOFU validation, jump connections, PTY channels, streaming SFTP channels, and local/remote/SOCKS5 port forwarding on macOS 15+ (with transparent OpenSSH fallback).

Secrets are represented only by opaque IDs in archives and encrypted with AES-GCM in a local user-only vault. Workspace exports never contain credential values. OpenSSH directory intent is passed as a safely quoted remote command, so it runs only after authentication; a failed `cd` leaves the login shell usable and shows a warning. It does not claim to restore remote processes.

SSH sessions automatically retry unexpected DNS, timeout, refusal, and transport failures after 1, 2, 4, 8, and 15 seconds. Authentication, host-key, proxy, and configuration failures are never retried automatically. Reconnection reuses the existing terminal view and scrollback; the behavior can be disabled in Settings. Connection tests are cancellable, have a hard timeout, and expose an in-memory diagnostic report without persisting credentials or terminal output.

Recordings are never automatic. SunShell records terminal output and resize events only after an explicit action; it does not emit asciinema input events. The default location is `~/Movies/SunShell Recordings` and can be changed in Settings.

## AI assistant

DeepSeek with `deepseek-v4-pro` is the default provider; OpenAI, compatible gateways and local Ollama remain available under Settings → AI. API keys default to SunShell's AES-encrypted local vault and may instead be stored in Keychain. Every saved or unsaved model configuration can run a real model-response connectivity test before use. Select terminal text and press `⌥⌘A`, or attach notes/text files from the AI inspector. The composer exposes provider switching, retry, `⌘↩` send and the mouse-selected target terminal. SunShell never sends scrollback, host/user/path metadata, recordings, environment variables, or credentials automatically. See [AI privacy](Docs/AI_PRIVACY.md).

## Remote Codex CLI and Claude Code agents

Install and sign in to Codex CLI or Claude Code on the remote SSH host first. SunShell does not copy local
provider tokens or OAuth files to that host.

1. Create or edit a connection, select **Password** or **Private key**, enable **Remember credential**, and
   optionally store it in macOS Keychain. A blank secret field on later edits means “keep the saved value.”
   On a first connection, leave **Automatically trust new host keys** disabled to review the fingerprint in
   SunShell's native approval dialog. Enable it to use OpenSSH `accept-new`; first-use keys are then saved
   automatically, while changed fingerprints remain blocked.
2. Open the right inspector, select **Agent**, then choose **New Remote Agent**.
3. Select the SSH host, remote repository, Codex CLI or Claude Code, Native or Terminal experience, and the
   permission profile. Read-only analysis is the default.
4. Native Codex uses App Server when available and falls back to JSON exec or the Terminal TUI. Native Claude
   uses stream-json for read-only work; write-enabled Claude sessions use the visible Terminal TUI.
5. Install `tmux` remotely for durable Terminal agents. Closing their tab offers Detach, Stop remote agent, or
   Cancel. Detached sessions can be opened again from the Agent inspector.

Saved SSH credentials are supplied to `/usr/bin/ssh` through SunShell's authenticated, short-lived AskPass
socket. If a saved value is rejected, SunShell opens a native retry sheet that can replace it or use a new
value once. Host-key confirmation is routed separately, so a password can never silently answer a fingerprint
prompt. The plaintext password is not stored in workspace JSON and is not forwarded to either agent CLI.

## Roadmap

1. Add signed universal DMG, notarization, Sparkle feed, license report, and release automation.
2. Add scalable playback indexes and optional recording markers for very large casts.
3. Expand terminal semantic shell integration (OSC 133), workspace agent observability, and ACP agent protocol support.

## License

MIT. SwiftTerm, Citadel, and SwiftNIO SSH are also used under their respective permissive licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
