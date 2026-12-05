# SunShell architecture

## Product boundary

SunShell restores **interface and connection context**, never a remote process. After relaunch it waits at the management console; when the user explicitly opens a workspace it rebuilds the pane tree, reconnects dependencies from jump host to target according to that workspace's restore policy, starts a new shell, and optionally applies a safely quoted directory-intent command. Users who need process persistence use `tmux` or an equivalent remote multiplexer.

## Data flow

1. `AppModel` owns a value-type schema-v8 `WorkspaceArchive` containing workspaces, tabs, pane trees, connection groups, SSH private-key references, transfers, and forwarding definitions.
2. Pane edits transform the recursive `PaneNode`; leaf IDs remain stable until a pane closes.
3. `TerminalRuntimeRegistry` owns exactly one PTY and SwiftTerm view per leaf ID, independent of SwiftUI view reconstruction.
4. `WorkspaceStore` atomically writes both the durable document and a crash-recovery snapshot.
5. Archives hold opaque secret IDs only. `ApplicationSecretStore` keeps credential bytes in an AES-GCM local vault; `AskPassBroker` uses a mode-0600, random-token Unix socket and classifies each OpenSSH prompt before returning a saved value or requesting native user approval.
6. `HostKeyStore` owns public TOFU fingerprints and returns an explicit first-use/trusted/changed decision.
7. The UI chooses a transport from `HostProfile.engine` and the full jump chain through `TransportSelectionPolicy` (uniformly gated on macOS 15+ for Citadel PTY, SFTP, and port forwarding). `/usr/bin/ssh` runs directly in SwiftTerm's PTY for maximum OpenSSH compatibility; Citadel is isolated in its own module behind `CitadelConnectionPool`, which shares multiplexed SSH connections (including jump chains) across PTYs, SFTP channels, and port forwards, deduplicates concurrent handshakes, and evicts idle connections after a 60-second grace window.
8. `SFTPManager` uses a pooled native `CitadelSFTPChannel` (streaming 32 KiB chunks with live upload/download progress and periodic subchannel handle recycling) for Citadel-eligible routes on macOS 15+, and falls back transparently to short-lived `/usr/bin/sftp` clients for OpenSSH routes, mixed jump chains, or unsupported key algorithms. On the OpenSSH path, `OpenSSHArguments` remains the single builder behind terminals, SFTP and forwarding, expanding manual jump chains into per-hop `ProxyCommand`s with each bastion's identity file and authentication policy. Host-key policy remains independent and is never changed merely because a password is saved.
9. `ForwardManager` opens native `CitadelForwardChannel` tunnels (local `-L`, remote `-R`, and dynamic SOCKS5 `-D`) over `CitadelConnectionPool` for Citadel-eligible routes on macOS 15+, and falls back to one isolated `/usr/bin/ssh -N -T` process per forward for OpenSSH compatibility routes. Runtime state is ephemeral; schema-v4 storage retains configuration and explicit restore intent only.
10. `WorkspaceTemplateService` deep-clones task context while regenerating workspace, tab, split, session, and forward identities. Templates remain inert snapshots until explicitly instantiated.
11. `TerminalRecordingService` serializes local, OpenSSH, and Citadel output through one actor. A separate `RecordingCatalog` indexes files outside the workspace archive, and the read-only player never creates a PTY or connection.
12. `TerminalRuntimeRegistry` classifies connection failures and applies the bounded `1, 2, 4, 8, 15` second reconnect policy. Automatic reconnect keeps the same session UUID, SwiftTerm view, scrollback, and recording stream; permanent authentication, host-key, proxy, and configuration errors stop immediately.
13. OpenSSH receives directory intent as a structured remote command after the destination argument, so it executes only after authentication. Connection tests are cancellable hard-timeout subprocesses and publish only an in-memory, redacted diagnostic report.
14. Terminal appearance application is diff-based: each runtime stores the last `AppliedTerminalAppearance` and `TerminalAppearance.apply` touches only the groups that changed (font, colors, native-opacity boundary, scrollback, behavior flags). An opacity-slider tick therefore performs no native view work; `changeScrollback` runs only when the scrollback length itself changes. The app shell and terminal use one centralized registry of ten paired light/dark presets plus a persisted custom theme. Each selected theme owns interface tokens plus terminal background, foreground, cursor, selection, and ANSI colors. A persisted terminal-opacity preference controls a single workspace-canvas backing layer in a non-opaque, full-alpha window; SwiftTerm's default CoreGraphics and Metal backgrounds stay clear while foreground glyphs and explicit ANSI cell backgrounds remain intact. Terminal glyphs use standard CoreText smoothing rather than SwiftTerm's thin-strokes mode. Terminal views reject vibrancy, keep their view and layer alpha at one, and explicitly refresh AppKit/Metal backing scale after crossing displays. An optional locally copied background image sits below the theme-color layer and has independent opacity and scaling preferences. Background blur is a boolean, fixed-strength, window-root sibling beneath every terminal: macOS 26 uses `NSGlassEffectView`, while macOS 14/15 use a full-alpha behind-window `NSVisualEffectView`. The effect is never an ancestor of terminal text and is forced off at full background opacity or under Reduce Transparency, so changing it cannot reapply fonts or fade glyph coverage. Visual state changes update native SwiftTerm colors in place without replacing a runtime-owned view.
15. `AIManager` owns provider profiles and active streams while `AIConversationStore` atomically persists conversations outside `WorkspaceArchive`, keyed by workspace UUID. OpenAI uses Responses and compatible providers use Chat Completions through an ephemeral `URLSession`.
16. Tabs, split-pane headers, and sidebar connections share one structured workspace drag state. Every terminal surface owns a permanent, full-size drop delegate; its left/right and top/bottom halves resolve to the nearest dock edge, with a small neutral center. Window, pane, sidebar, inspector, and dock-preview gestures share `TerminalInteractiveResizeCoordinator`: the terminal grid stays at its pre-drag size, is clipped from the top-left without scaling glyphs, and receives one final frame/PTY resize when the outermost gesture ends. A tab inserts its complete pane tree, a connection creates one new SSH leaf, and a split leaf can move directly beside another leaf. Tab-bar drops use an exact provisional insertion slot. A single-leaf header is the tab drag itself, while extracting a leaf from a split collapses only the source branch at commit time. Leaf UUIDs are never regenerated, so every PTY, SSH channel, recording and scrollback buffer remains attached to its existing runtime.
17. `AgentAPIProfileStore` persists global Claude Code and Codex CLI endpoint metadata separately from workspaces and Agent event journals. Agent sessions freeze a non-secret profile snapshot plus an opaque secret reference. Native SSH launches read the referenced value only at process start, send it through an ordered stdin bootstrap, and redact it before any stdout, stderr, or JSON event reaches persistence.
18. `LocalFileBrowserManager` keeps in-memory navigation state per local terminal and reads only the active directory on a background task. It follows runtime directory updates until manual navigation pauses the link, watches the visible directory for changes, and routes deletion through the macOS Trash. Local file operations remain separate from `SFTPManager` and do not change the workspace schema.
19. The application route always starts at the management console. Workspace restore preparation, PTY creation,
    Agent reattachment, and forward-restore prompts are deferred until an explicit workspace open. Returning to
    the console retains already-created runtime registry entries.
20. Manual private-key connections refer to schema-v8 `SSHPrivateKeyReference` records. Network entry points
    materialize temporary host profiles with the referenced path and opaque passphrase ID; the private-key bytes
    never enter the archive. SSH config aliases remain live and bypass this registry.
21. `GitManager` follows the active terminal's OSC 7 directory unless the user explicitly pins a transient path.
    Repository UI state and commit drafts are cached in memory by repository ID and never enter
    `WorkspaceArchive`. Discovery records both the worktree-private Git directory and `--git-common-dir`, so linked
    worktrees monitor their index/HEAD and their shared refs/config. Local repositories use classified FSEvents with
    a 300 ms debounce and a low-frequency fallback. An SSH refresh reads the requested status, refs, remotes,
    history, and selected diff through one length-framed OpenSSH snapshot; parsing and filtering run on a worker
    actor. While visible and active, a persistent SSH monitor fingerprints status, refs, and remotes with an
    adaptive 2–10 second interval. Mutations are serialized by repository rather than by the selected pane, so
    independent repositories can progress concurrently and an operation finishes and reconciles its original
    repository after the user switches terminals.

The Git data path is sized against a working baseline of roughly 10,000 changed paths, 50,000 refs, and a
300 ms SSH round trip. A visible-section SSH refresh therefore uses one process/round trip regardless of how many
metadata sections it needs, status categories are computed once, refs and changes are filtered off the main actor,
and the UI materializes at most 500 result rows per page.
22. Sidebar AI's composer-level **Agent** mode binds one Native session to an
    `AIConversation` and the terminal selected for its first prompt. It is
    backed by `NativeAgentHarness`, the in-process Swift Agent loop. The harness consumes
    provider-neutral `AgentModelMessage` values, executes bounded
    `read/list/search/edit/write/shell` tools through an `AgentExecutionTarget`,
    serializes mutation batches, and preserves model tool-result ordering.
    `OpenAICompatibleAgentModelProvider` alone owns Responses and Chat
    Completions DTO conversion. Local and OpenSSH targets share sandbox,
    digest, approval, queue, and recovery rules; provider traffic and API
    credentials never cross the SSH boundary.
23. `NativeAgentSessionStore` appends versioned, parent-linked JSONL records
    with mode 0600. User and queued input is durable before acceptance, complete
    assistant messages are durable before tool execution, and start/finish
    records bracket each tool. Recovery ignores only an incomplete final line
    and turns unfinished tools into non-replayable interrupted results.

## Runtime health and recovery

Local shells are launched with a conventional macOS environment and the user's normal startup files. If a new local PTY remains completely blank for five seconds, the runtime changes to `stalled` without destroying the pane. The user can restart the same shell with startup files disabled (`zsh -f` or Bash `--noprofile --norc`). This keeps broken prompt plug-ins and protected external-volume paths from making the whole workspace unusable while leaving normal startup behavior unchanged.

SunShell never eagerly enumerates mounted external volumes at launch. Volume access is initiated only by an explicit shell or file action, preventing a pending macOS privacy decision from blocking unrelated repository and terminal I/O.

OpenSSH manual profiles resolve `jumpHostIDs` through `JumpHostResolver`. Dependencies are emitted once in gateway-to-target order, missing references and cycles are rejected before launch, and fully manual routes become a nested, safely quoted `ProxyCommand` so every hop retains its own managed private key and authentication policy. Config aliases remain aliases inside `ProxyJump` so system OpenSSH continues to resolve live config.

## Restore ordering

The reconnect coordinator will treat host profiles as a directed acyclic graph:

```text
jump-1 -> jump-2 -> target -> PTY/SFTP/forwards -> directory intent -> inspector state
```

Cycles and missing hosts must fail before network activity. Independent branches may reconnect concurrently. A failed directory change is a non-blocking pane notice and never closes the newly connected shell.

## Security invariants

- Never place passwords, private-key bytes, or passphrases in models, logs, snapshots, crash metadata, or default exports.
- Never interpolate a directory or snippet variable into a shell command without the relevant quoting/validation strategy.
- A changed host fingerprint is blocking; only an explicit user action can replace it.
- Local forwards and SOCKS listeners default to `127.0.0.1`.
- Snippets insert text by default and do not automatically press Return.
- Snippet variables must resolve before insertion; the final command is sent to one explicitly selected running terminal without a trailing newline.
- Destructive SFTP operations require a target-specific confirmation.
- Terminal output recording is off by default, scoped per session, and never writes asciinema input events. Headers exclude commands, host names, users, directories, and credential values.
- Recordings write to mode-0600 `.cast.partial` files and are atomically finalized; complete JSON lines can be recovered after an interrupted application run.
- Template capture never copies terminal output, transfer jobs, recording state, or forwarding restore intent.
- Sidebar AI requests contain only user-authored conversation history and
  explicitly attached, size-limited text. Provider keys stay behind opaque
  secret IDs; request bodies and authentication headers are never logged or
  forwarded across an HTTP origin boundary. Provider-controlled text is
  credential-redacted across stream fragments before UI or persistence.
- Sidebar AI code blocks require a user click and are inserted into the selected
  running session without trailing newline. Sidebar AI's assistant mode has no
  command execution, SFTP mutation, or transport-control tools.
- Sidebar AI's assistant mode remains read-only. Its separately selected Agent
  mode runs SunShell Native; read-only and workspace-write sandboxes cannot
  escape canonical configured roots even through symbolic links, and approval
  never elevates the sandbox. Existing-file writes require a digest observed by
  an earlier read and commit through an adjacent temporary file.
- Native Agent provider requests may contain automatically discovered project
  guidance and model-selected file or command results. Provider keys remain
  local and are neither persisted in canonical/event journals nor injected
  into an SSH command, environment, or host filesystem.
- Agent API credentials never enter a workspace, Agent profile file, CLI argument, process environment inherited by local SSH, remote command string, or event journal. Only the remote CLI receives the value after the authenticated SSH channel exists.
- Git paths are always passed after `--` in structured argument arrays. Branch creation first passes
  `git check-ref-format --branch`, and ref/remotes use option-terminated structured arguments. Status uses porcelain-v2 NUL records;
  diffs disable color, text conversion, and external diff drivers. Inline and large previews are capped at 2 MiB /
  5,000 lines and 16 MiB / 50,000 lines respectively, while an explicit read-only stream has a 64 MiB hard cap.
  Remote snapshot and monitor scratch directories use `umask 077`, SSH working directories use the existing
  quoting boundary, and Git runtime state, patches, and commit messages are never written into workspace snapshots.
  Pull uses `--ff-only`; the UI exposes no force-push path.

## AI assistant

Provider profiles are global non-secret configuration stored separately from the workspace archive. API keys use the existing encrypted local vault or Keychain. Remote endpoints require HTTPS; loopback HTTP is permitted for local Ollama. Provider sessions are ephemeral, hold no cookies or cache, and follow redirects only when scheme, normalized host, and effective port remain identical. Model discovery uses `/v1/models` with manual model-ID fallback, and streaming uses incremental SSE parsing with cancellation and fragment-safe credential redaction. Retries are limited to pre-output network, 429, and 5xx failures so partial answers cannot be duplicated.

Fresh and upgraded installations receive a one-time DeepSeek `deepseek-v4-pro` default profile without embedding any credential in source or preferences. If the local encrypted vault already contains the stable DeepSeek secret reference, the profile links to that opaque ID. Users can subsequently change or delete the default without migration code recreating it.

Conversation files use mode 0600 atomic writes under Application Support and are associated with a workspace UUID without entering workspace snapshots or templates. Therefore current workspace exports exclude AI history by construction. Context sanitization removes ANSI sequences, rejects binary/non-UTF-8 data, caps each attachment at 32 KB and all attachments at 64 KB, and never reads SwiftTerm scrollback. Terminal selection uses SwiftTerm's explicit selection API only.

## Sidebar AI Agent mode

The Sidebar AI Agent mode runs SunShell Native and reuses a frozen, non-secret
snapshot of the selected Sidebar AI provider,
including its API dialect, model, timeout, and editable context-window size.
The API key remains an opaque local vault/Keychain reference. Responses and
Chat Completions streams are normalized into text, reasoning, fragmented tool
arguments, usage, and stop-reason events before entering the harness.

The mode switch lives immediately before the Sidebar AI text editor. The first
Agent-mode send captures the active local or SSH terminal and its current
directory, creates the Native session, and stores its opaque session UUID on
the AI conversation. Subsequent sends resume that session when needed or enter
its Steer queue while a turn is active. No Native Agent picker or launch wizard
is involved; the separate Agent CLIs inspector contains only Codex CLI and
Claude Code.

At launch the Agent snapshots `AGENTS.md` and `CLAUDE.md` from the Git root
toward the working directory. Each source is limited to 32 KiB, all sources to
128 KiB and 25% of the configured model window, with closer sources retained
first. Automatically discovered instruction-file symlinks are skipped rather
than followed outside the project. Context pressure uses provider usage when
available plus conservative estimates for new material. Compaction retains complete recent tool
call/result groups and asks the same model, with tools disabled, for a
structured checkpoint. The checkpoint remains user-priority, untrusted
historical context rather than being elevated to a system/developer
instruction. A provider overflow can trigger one compact-and-retry.

Read-only exposes `read`, `list`, and `search`. Workspace Write additionally
exposes digest-guarded `edit` and `write` within canonical roots. Full Access
adds arbitrary paths and `shell`; approval policy still applies independently.
Pure read batches run at most four operations concurrently. A batch containing
any mutation is executed in model order, while results always return in
original call order. Steer and Follow-up queues are separate FIFO streams:
Steer is consumed between complete tool batches; Follow-up is consumed only
when the Agent would otherwise finish.

## Remote Agent API profiles

Remote Agent API profiles are versioned mode-0600 files under `Application Support/TaskShell/Agents`. The built-in Claude preset contains only DeepSeek's Anthropic-compatible base URL and model identifier; it never contains a credential. Codex profiles configure an isolated per-process custom provider with a stable internal ID, a user-supplied base URL, `wire_api = "responses"`, and an environment-key reference. SunShell does not edit the remote user's Claude or Codex configuration files.

The profile editor validates HTTPS endpoints (with loopback HTTP allowed for development), stores API keys in the encrypted local vault or macOS Keychain, and performs an explicit minimal model request when the user selects **Save & Test**. Claude tests append `/v1/messages`; Codex tests append `/responses`. Local and remote test helpers reject cross-origin redirects; successful summaries and bounded error bodies are credential-redacted before display.

## Persistence evolution

`schemaVersion` is monotonic. Version 2 decodes a version-1 `paneTree/activePaneID` pair into one `WorkspaceTab` while preserving every pane UUID, note, and restore policy. Version 3 adds the transfer queue; jobs left queued or running after shutdown become failed/interrupted and require explicit retry. Version 4 adds session-bound port-forward definitions and restore intent without persisting process state. Version 5 makes recording state strictly ephemeral and clears stale legacy `isRecording` values while preserving every pane identity and task context. Version 8 adds persisted connection groups and reusable private-key references. Legacy group strings become case-insensitive group identities; legacy manual key paths migrate only when path and opaque secret references are compatible, so stored credentials are never merged accidentally. Workspace migrations never include credential values or private-key bytes. Legacy Keychain credentials are copied into the local vault on first use. Import/export uses the same versioned envelope but is a separate user action from routine snapshots.

## Terminal recordings

The local/OpenSSH SwiftTerm subclass observes PTY output before rendering; Citadel observes the same bytes before feeding its managed terminal view. Both paths enqueue ordered output and resize events into `TerminalRecordingService`. Incremental UTF-8 decoding retains scalars split across transport chunks, ANSI and TrueColor sequences remain intact, and `ContinuousClock` produces monotonic event offsets. Stopping, disconnecting, closing a pane, process exit, or application termination drains queued events before finalizing the cast.

The recording catalog is stored beside the `.cast` files and is deliberately separate from `WorkspaceArchive`, so ordinary workspace export contains neither terminal output nor recording paths. Playback parses asciinema v2 into a read-only SwiftTerm surface, ignores input and marker events, and implements seeking by resetting and replaying preceding output without delays.

## OpenSSH SFTP

SFTP operations use structured process arguments and newline-rejecting quoted batch commands. Concurrent pipe readers cap complete listing/metadata output at 16 MiB and retain only 64 KiB diagnostic tails for transfers and stderr, preventing child-process deadlock and unbounded disk or memory growth. Directory listings become typed `RemoteFileEntry` values; destructive deletion is recursive in the client but requires a path-specific UI confirmation. Transfers execute one at a time, download into an adjacent temporary path, and move into place only after success. Failed jobs remain in schema-v3 storage for safe from-scratch retry; resumable partial transfers are intentionally out of scope.

## OpenSSH forwarding

Each forward uses a separate OpenSSH process with `ExitOnForwardFailure`, disabled connection sharing, and one structured SunShell `-L`, `-R`, or `-D` specification. SSH config aliases remain live and may also contribute forwarding directives from the user's config. Stderr is drained continuously into a 64 KiB in-memory tail rather than a predictable or unbounded temporary file. Loopback is the default for SunShell definitions; non-loopback starts require confirmation. Successful starts set restore intent, explicit stops clear it, and application relaunch asks before opening replacement SSH connections. The UI reports process health and uptime rather than incomplete byte counters.

## Workspace templates

Templates use the existing `Workspace.isTemplate` marker and live beside ordinary workspaces in the archive, but the sidebar never selects them as runnable workspaces. Capture and instantiation are deep snapshot operations: task context is preserved, every structural identity is remapped, SSH sessions return to connecting state, local sessions return to idle, and cloned forwards remain stopped. Ordinary workspace duplication uses the same identity remapping but leaves SSH disconnected. Missing host references produce an explicit failed SSH pane and can never fall through to a local shell.
