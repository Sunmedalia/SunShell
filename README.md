# TaskShell

TaskShell is a native macOS workspace for local shells and SSH tasks. Its unit of work is not a connection: it is a **recoverable task context** containing terminal panes, directory intent, SFTP location, snippets, notes, and inspector state.

> Status: **v0.6 developer preview**. Focusable SwiftTerm PTYs, stable per-session runtimes, reusable workspace templates, tabs and recursive panes, OpenSSH profiles/config aliases and nested jump chains, Keychain-backed AskPass, SFTP, and session-bound local/remote/SOCKS forwarding are implemented. Citadel PTY and forwarding remain behind their transport boundary for a later release.

## Requirements

- macOS 14 or newer
- Swift 6
- Full Xcode installation for creating a signed `.app`, UI tests, and notarization

## Run

Open `Package.swift` with Xcode and run the `TaskShell` executable scheme, or:

```bash
swift run TaskShell
```

Create and ad-hoc sign a launchable local app bundle:

```bash
make app
open dist/TaskShell.app
```

Run core tests without building the app target:

```bash
swift test
```

Build-check the Intel target from Apple Silicon:

```bash
swift build --triple x86_64-apple-macosx14.0
```

TaskShell is intentionally not sandboxed because a general-purpose terminal must be able to launch user tools. macOS may still ask for access when shell startup files reference external or network volumes; the app bundle includes the corresponding privacy descriptions.

## Architecture

```mermaid
flowchart LR
    UI[SwiftUI workspace shell] --> Core[TaskShellCore]
    UI --> Term[SwiftTerm AppKit TerminalView]
    Core --> Store[Versioned JSON snapshots]
    Core --> Keychain[macOS Keychain]
    Core --> Boundary[SSHTransport]
    Boundary --> OpenSSH[/usr/bin/ssh in PTY]
    Boundary --> Citadel[Citadel adapter]
    Citadel --> NIOSSH[SwiftNIO SSH]
```

- `TaskShellCore`: dependency-free domain models, versioned migrations, recursive pane/template cloning, safe shell/SFTP quoting, persistence, Keychain, one-time AskPass broker, SSH config import, and transport protocols.
- `TaskShellApp`: SwiftUI navigation/inspector, connection management, OpenSSH SFTP/forwarding managers, and AppKit-hosted stable SwiftTerm local/OpenSSH runtimes.
- `TaskShellAskPass`: small bundled helper that retrieves one secret over a protected one-time Unix socket.
- `TaskShellCitadel`: the only target allowed to know Citadel APIs.

Secrets are represented only by opaque Keychain IDs in archives. Workspace exports never contain credential values. Directory restoration uses a separately quoted `cd -- '<path>'` command in a new shell; it does not claim to restore remote processes.

## Roadmap

1. Complete Citadel authentication, TOFU host-key store, PTY stream, and dependency-ordered jump reconnection.
2. Add explicit `.cast` recording and richer migration fixtures.
3. Add signed universal DMG, notarization, Sparkle feed, license report, and release automation.

## License

MIT. SwiftTerm, Citadel, and SwiftNIO SSH are also used under their respective permissive licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
