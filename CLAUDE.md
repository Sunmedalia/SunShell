# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project overview

SunShell is a native macOS SwiftUI/AppKit app: a workspace for local shells and SSH sessions. Its unit of work is
a **recoverable task context** (terminal panes, directory intent, SFTP location, snippets, notes, inspector state),
not a bare connection. The app boots at a local management console; opening a workspace explicitly starts that
workspace's restore flow, and returning to the console leaves already-open terminal runtimes running.

## Build, test, and run commands

- `swift package resolve` — resolve dependency versions pinned in `Package.resolved`.
- `swift run SunShell` / `make build` — build and run the dev executable.
- `make test` or `swift test --parallel` — run all XCTest suites in parallel.
- Run a single test: `swift test --filter TestClassName/testMethodName` (or `--filter TestClassName` for a whole class).
- `bash Tests/Integration/open-ssh-forwarding.sh` — shell-based integration check for OpenSSH forwarding; run this whenever forwarding logic changes.
- `make app` — build and ad-hoc sign a release `dist/SunShell.app`; `make debug-app` for a debugger-attachable build.
- `swift build --triple x86_64-apple-macosx14.0` — build-check the Intel target from Apple Silicon.
- `make verify` — parses/compiles sources directly with `swiftc` as a fallback when SwiftPM's ManifestAPI is out of sync with the installed `swiftc` (e.g. partial CLT updates).
- `swiftlint lint --strict --config .swiftlint.yml` — lint. Only these rules are enabled: `duplicate_imports`, `force_cast`, `force_try`, `force_unwrapping`, `trailing_whitespace`, `vertical_whitespace`. Force casts/tries/unwraps are rejected — avoid them.

Always run `make test` and SwiftLint before considering a change complete. UI tests and signed packaging require a full Xcode install.

Requires macOS 14+ and Swift 6. Full Xcode is required for signed `.app` builds, UI tests, and notarization.

## Module layout (`Sources/`)

- **`TaskShellCore`** — dependency-free domain models: schema-v8 `WorkspaceArchive` and migrations, persistence,
  asciinema recording/catalog services, recursive pane/template cloning, safe shell/SFTP argument quoting, the
  AES-GCM credential vault, the AskPass broker protocol, SSH config import, and transport protocols. No SwiftUI/AppKit.
- **`TaskShellApp`** — the SwiftUI app: navigation/inspector, recording library/playback, connection management,
  credential/host-key prompt UI, OpenSSH SFTP/forwarding managers, and AppKit-hosted SwiftTerm runtimes (local/OpenSSH/Citadel).
- **`TaskShellCitadel`** — the *only* target allowed to import Citadel/NIOSSH APIs. Implements managed auth, TOFU
  host-key validation, jump-host chains, and PTY channels for the Citadel transport (macOS 15+). Keep this boundary
  isolated — do not leak Citadel types into `TaskShellApp` or `TaskShellCore`.
- **`TaskShellAskPass`** — a small standalone executable that routes typed OpenSSH prompts over a protected,
  per-process, mode-0600 Unix socket back to the app.

Tests mirror this layout in `Tests/TaskShellCoreTests/` and `Tests/TaskShellAppTests/`; `Tests/Integration/` holds
shell-based checks. Keep core domain logic out of views, and preserve the transport boundary described below.

## Architecture (read `Docs/ARCHITECTURE.md` for full detail)

Key ownership objects and how data flows through them:

1. `AppModel` owns the schema-v8 `WorkspaceArchive` value type (workspaces, tabs, pane trees, connection groups,
   SSH private-key references, transfers, forwarding definitions).
2. Pane edits transform the recursive `PaneNode`; leaf UUIDs stay stable until a pane actually closes.
3. `TerminalRuntimeRegistry` owns exactly one PTY + SwiftTerm view per leaf ID, independent of SwiftUI view
   reconstruction — never recreate a runtime just because a view redraws.
4. `WorkspaceStore` atomically persists both the durable document and a crash-recovery snapshot.
5. Secrets are opaque IDs only in archives; `ApplicationSecretStore` holds bytes in an AES-GCM local vault.
   `AskPassBroker` classifies each OpenSSH prompt and either supplies a saved value or requests native approval.
6. `HostKeyStore` holds TOFU fingerprints and returns an explicit first-use/trusted/changed decision — a changed
   fingerprint always blocks and only explicit user action can override it.
7. Transport is chosen per `HostProfile.engine`: `/usr/bin/ssh` runs directly inside SwiftTerm's PTY (max OpenSSH
   compatibility); Citadel is the isolated managed alternative.
8. `SFTPManager` spins up short-lived `/usr/bin/sftp` clients per profile; agent/key-only auth uses batch mode,
   saved-secret auth is forced through AskPass (OpenSSH batch mode disables prompts).
9. `ForwardManager` owns one `/usr/bin/ssh -N -T` process per local/remote/SOCKS forward; forwarding state is
   ephemeral at runtime, with schema-v4 storage retaining only configuration/restore intent.
10. `WorkspaceTemplateService` deep-clones task context, regenerating every structural identity; templates are
    inert until explicitly instantiated.
11. `TerminalRecordingService` (an actor) serializes local/OpenSSH/Citadel output; `RecordingCatalog` indexes
    `.cast` files outside the workspace archive; playback never opens a PTY or connection.
12. `TerminalRuntimeRegistry` also owns reconnect policy: DNS/timeout/refused/unexpected-transport failures retry
    at `1, 2, 4, 8, 15` seconds; auth, host-key, proxy, and config failures never auto-retry.
13. `AIManager` owns provider profiles/streams; `AIConversationStore` persists conversations outside the workspace
    archive, keyed by workspace UUID.
14. `AgentAPIProfileStore` persists global Claude Code / Codex CLI endpoint metadata separately from workspaces.
    Agent sessions freeze a non-secret profile snapshot plus an opaque secret reference; native SSH launches read
    the secret only at process start and redact it before any output reaches persistence.
15. `LocalFileBrowserManager` tracks per-terminal local navigation state on a background task, independent of
    `SFTPManager` and the workspace schema.
16. The app route always starts at the management console; workspace restore, PTY creation, Agent reattachment,
    and forward-restore prompts are deferred until a workspace is explicitly opened.

### Security invariants (do not violate)

- Never place passwords, private-key bytes, or passphrases in models, logs, snapshots, crash metadata, or default exports.
- Never interpolate a directory or snippet variable into a shell command without the established quoting/validation
  strategy (see `TaskShellCore` safe-quoting helpers).
- A changed host fingerprint always blocks; only explicit user action can replace it.
- Local forwards and SOCKS listeners default to `127.0.0.1`.
- Snippets/AI-inserted commands insert text only — never auto-press Return, and code blocks require a user click.
- Recording is off by default, scoped per session, and never emits asciinema input events; `.cast.partial` files
  are mode-0600 and atomically finalized.
- Agent API credentials never enter a workspace, Agent profile file, CLI argument, process environment inherited
  by local SSH, remote command string, or event journal — only the remote CLI receives the value, post-auth.
- AI requests contain only explicitly attached, size-limited content (32KB/attachment, 64KB total); provider keys
  stay behind opaque secret IDs and are never logged.

`schemaVersion` on `WorkspaceArchive` is monotonic — see `Docs/ARCHITECTURE.md`'s "Persistence evolution" section
before touching migration code; each version has specific compatibility guarantees (e.g. v8 connection groups/key
references, v5 ephemeral recording state) that must be preserved.

## Coding conventions

- Four-space indentation; `UpperCamelCase` types, `lowerCamelCase` members; filenames match their primary type
  (e.g. `ConnectionTester.swift`).
- No force casts/tries/unwraps (SwiftLint enforced).
- Keep core domain logic out of SwiftUI views; keep the Citadel/NIOSSH boundary confined to `TaskShellCitadel`.

## Testing conventions

Swift Testing (`import Testing`, `@Test` functions, `#expect`/`#require`) — not XCTest. Test files are
`*Tests.swift` with behavior-focused function names, colocated with the target they cover. New logic should cover
success, failure, and migration/recovery paths where relevant. Changes to forwarding must also pass
`Tests/Integration/open-ssh-forwarding.sh`. The suite runs fully parallel: tests that race wall-clock timers or
spawn real processes need generous margins.

## Commits and PRs

Conventional Commit style, short imperative subjects (`feat: add ...`, `fix: restore ...`, `chore: ...`), one
focused change per commit. PRs should describe user-visible behavior, list verification commands run, and call out
persistence-schema, credential-handling, localization, or dependency changes explicitly. Never commit secrets,
private keys, or `.build`/`dist` contents.
