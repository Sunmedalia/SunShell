# TaskShell

TaskShell is a native macOS workspace for local shells and SSH tasks. Its unit of work is not a connection: it is a **recoverable task context** containing terminal panes, directory intent, SFTP location, snippets, notes, and inspector state.

> Status: **v0.3 developer preview**. Focusable SwiftTerm PTYs, stable per-session runtimes, startup-stall recovery, tabs and recursive panes, OpenSSH profiles/config aliases and nested jump chains, explicit reconnect controls, Keychain-backed AskPass, insert-only command snippets, schema-v2 snapshots, bilingual resources, and the native three-column shell are implemented. Citadel PTY/SFTP/forwarding remains behind its transport boundary for a later release.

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

- `TaskShellCore`: dependency-free domain models, versioned tab migration, recursive pane tree, safe shell quoting, persistence, Keychain, one-time AskPass broker, SSH config import, and transport protocols.
- `TaskShellApp`: SwiftUI navigation/inspector, connection management, and AppKit-hosted stable SwiftTerm local/OpenSSH runtimes.
- `TaskShellAskPass`: small bundled helper that retrieves one secret over a protected one-time Unix socket.
- `TaskShellCitadel`: the only target allowed to know Citadel APIs.

Secrets are represented only by opaque Keychain IDs in archives. Workspace exports never contain credential values. Directory restoration uses a separately quoted `cd -- '<path>'` command in a new shell; it does not claim to restore remote processes.

## Roadmap

1. Complete Citadel authentication, TOFU host-key store, PTY stream, and dependency-ordered jump reconnection.
2. Add SFTP browser and retryable transfer queue.
3. Add local/remote/SOCKS forwards with loopback-only defaults.
4. Add workspace templates, explicit `.cast` recording, richer migration fixtures, and Docker SSH integration tests.
5. Add signed universal DMG, notarization, Sparkle feed, license report, and release automation.

## License

MIT. SwiftTerm, Citadel, and SwiftNIO SSH are also used under their respective permissive licenses. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
