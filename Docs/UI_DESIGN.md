# SunShell interface design

SunShell uses a compact native macOS visual language for developers who keep several local and remote tasks visible at once. System typography handles navigation and controls, SF Mono handles machine-readable values, and the terminal uses a locally installed monospaced family selected from a validated font list. Terminal typography supports a heavier-stroke option without changing the character grid.

The app icon uses a full-canvas, flat illustration: a designed outer sun surrounds only the `>_` terminal
prompt. Its high-contrast nested marks remain readable at Finder and Dock sizes without shadows, texture, or
small decorative detail. `Assets/SunShellIcon.svg` is the editable source; run
`Scripts/generate-app-icon.sh` to regenerate the 1024px PNG and packaged ICNS resources.

Every application launch starts at the management console. Its fixed navigation lists Overview, Connections,
Workspaces, and SSH Keys. Connection groups expand directly beneath the Connections navigation item. Resource
pages use a native selectable list with a read-only details inspector; a single click only inspects, while a
double-click, Return, or the explicit primary button opens the resource. Connection and workspace lists support
multiple selection and expose bulk actions in a contextual action strip.

Resource filter bars always remain attached to the top edge, including empty and filtered-empty states; only the
empty-state message may use the remaining space. Connections can be dropped onto named groups or Ungrouped.
Every drop moves the original Connection record into the destination group. All Connections is a deduplicated
aggregate of machines, so changing group membership never creates another row or adds a `Copy` suffix.

Overview workspace rows use the same resource behavior: single-click selects and reveals the read-only detail,
while double-click opens the workspace. Active workspace details provide an explicit, confirmed Stop action
that ends owned terminals, Agents, forwards, and recordings without deleting the saved layout.
Overview, Connections, Workspaces, and SSH Keys do not reserve permanent inspector space. Selecting a resource reveals
a full-height trailing inspector beside the page; closing it returns the complete width to the resource list.

SSH Keys accepts either a reference to an existing local private-key file or key material pasted manually.
Pasted keys are validated before import and written to SunShell-managed Application Support storage with
owner-only permissions; their contents never enter the workspace archive. External references remain untouched,
while removing an unreferenced manually imported key also removes its managed file after explicit confirmation.

Overview leads with a live background-activity band rather than decorative statistics. It aggregates running
workspaces, terminals, SSH sessions, Agents, forwards, and recordings, then surfaces failed runtime operations
and unusable private-key references as actionable items. It never probes the network automatically. No terminal,
SSH connection, Agent, recording, or port forward starts
until the user opens a workspace or explicitly connects. Returning to the console is a presentation change only
and must not replace or stop runtime-owned terminal views.

Within an open workspace the sidebar is a context switcher, not a resource browser: a single click switches
workspaces there by design, which is the one intentional exception to the click-inspects contract.

Terminal-originated actions are policy-gated: web and mail links open directly while every other scheme asks
first; multi-line or oversized pastes show a confirmation with a paste-as-one-line option; the bell plays an
optional sound, and background tabs show a bell badge until reactivated. A scroll-to-bottom control appears
whenever the viewport leaves the end of scrollback.

The terminal sidebar keeps workspace management available without returning to the console. Hovering or selecting
a workspace reveals its action menu, and the same actions are available from the context menu. Rename validates
the shared unique-name rules; Delete confirms the runtime impact before stopping owned activity and removing the
saved workspace.

The AI & Agents console centralizes sidebar AI providers, Claude Code/Codex API profiles, and confirmed remote
CLI installation. Installation can provision Node.js/npm, installs non-root tools under `~/.local`, and verifies
the selected CLI. API credentials remain in SunShell Vault or macOS Keychain and are injected only when an Agent
starts; the installer never persists API credentials on the remote server.

The Sidebar AI composer has an Assistant/Agent mode button immediately before
the text editor. Assistant keeps the read-only terminal-copilot behavior.
Sending the first prompt in Agent mode binds one built-in SunShell Native
context to that AI conversation and to the currently selected terminal target;
later prompts continue or steer it without opening an Agent picker or launch
wizard. Tool events and approvals appear inline with the conversation. The
separate Agent CLIs inspector lists only Codex CLI and Claude Code sessions.

The application shell is flat and shadow-free. Light mode uses cool white and blue-gray surfaces; dark mode uses graphite-blue surfaces. Thin separators establish hierarchy without gray overlays. Sidebar and Inspector remain opaque. The workspace window and SwiftTerm/Metal backing layers support real alpha compositing, so terminal background opacity reveals the desktop behind the terminal canvas instead of merely blending two in-app colors. Reduce Transparency still forces an opaque surface.

The shared density scale uses 28-point icon actions, 32-point standard controls,
34-point navigation rows, 38-point tab bars, and 30-point terminal identity
strips. A 24-point icon action is reserved for dense pane headers. Icon-first
actions always retain a tooltip and accessibility label. Page headers are 64
points high; filter bars are 44 points high; primary content is capped at 1,120
points and switches from side-by-side groups to a vertical flow when space is
tight. Spacing follows 4, 6, 8, 12, 16, 20, and 24-point steps, while cards use
quiet 7, 9, or 11-point continuous corners. Workspace toolbar creation and
split actions are grouped into menus so Console, Sidebar, Focus, and Inspector
remain immediately reachable.

Appearance is driven by ten paired light/dark presets: Ocean Current, Amethyst, Pine, Ember, Sakura Mist, Graphite, Nord Frost, Solarized, Dracula, and Tokyo Night. Ocean Current preserves the original SunShell palette. Preset terminal palettes maintain at least 7:1 foreground contrast, 4.5:1 ANSI and selection contrast, and 3:1 cursor contrast. A persisted custom theme can separately configure light and dark interface surfaces, terminal colors, selection, and the six ANSI anchors used to generate the complete 16-color palette. Custom terminal colors are never silently rewritten; the editor instead identifies contrast concerns in place. Users may follow the macOS appearance or force light or dark mode, override the shared accent color, and set terminal background opacity from 20 to 100 percent; SunShell adjusts custom accents to retain readable interface contrast. An optional imported background image is copied into local Application Support storage and supports fill, fit, or stretch plus independent image opacity. The terminal theme color is composited over the image with the configured background opacity, while glyph foreground colors remain fully opaque. Font family and size remain local settings. Theme, image, and opacity changes update existing SwiftTerm and recording-playback surfaces in place and must never recreate a terminal runtime or PTY.

The compact focus rail is reserved for the selected workspace. Workspace tabs use quiet raised pills without an accent underline. Every terminal leaf is an independent eight-point rounded card with an always-visible compact identity strip, an eight-point split gap, and a centered one-point resize rule. Active panes strengthen only their neutral border and header surface; terminal canvases never receive a full-height colored rail. Status colors are semantic: green for connected, orange for transient work, and red for blocked or failed states. Motion is limited to short selection and panel transitions and is disabled when Reduce Motion is active.

Dragging across the tab bar reorders tabs immediately so neighboring tabs yield while the pointer is still moving. Holding over another tab during a pane or connection drag briefly activates the destination without ending the drag. Moving toward a terminal pane opens a continuous live preview: dock zones cover the entire pane as halves — anywhere in the left half splits left, and so on — with no dead zone in the middle; the existing pane smoothly yields the exact space the incoming item will occupy, and the preview follows between edges without showing separate target buttons. Releasing composes the complete source tab at that exact location; leaving the edge restores the current layout. The complete identity strip of every pane, including the active pane, is draggable with no separate grip button. It can be dropped directly on another pane edge to rearrange the split, onto the tab bar to become a normal tab at the pointer position (a ghost tab previews the insertion slot while neighboring tabs slide aside), or onto another workspace's sidebar row to move it there — all without restarting its runtime, since sessions are keyed by stable UUIDs independent of workspace structure. A sidebar connection dropped into a terminal half opens a new SSH split, while dropping it into the tab bar opens a new tab. When the drop commits, the source branch collapses and its adjacent sibling immediately fills the vacated space. Header controls remain clickable. A restored tab remains fully draggable and can be docked into any other tab again. The same composition actions are also available from the tab context menu.

Controls retain keyboard focus, VoiceOver labels, and native behavior. UI reconstruction, hovering, resizing, Settings, and Inspector changes must never replace a runtime-owned SwiftTerm view or restart its PTY.

The right Inspector always occupies the full workspace height and anchors its title and content at the top, including empty and error states. Its tool selector scrolls horizontally rather than compressing icons. The Files panel follows the active terminal: local terminals show a compact native file list for the live working directory, while connected SSH terminals retain the SFTP browser. Local navigation pauses automatic directory following until the user explicitly resumes it. Toolbars, breadcrumbs and filtering remain fixed above the scrolling list; destructive local actions move items to the macOS Trash rather than deleting them permanently.

Entering a local or SSH Git repository automatically opens the Git Inspector once for that repository. Manually
selecting another tool is respected for the same session and repository until the terminal enters a different
repository. A manually supplied Git directory is visibly pinned and can resume following the terminal in one
click. The Inspector widens to at least 420 points and provides Changes, History, and Branches views. Changes and
branches support background search and reveal large result sets in 500-row increments; history remains paginated
in 100-commit pages. Changes groups conflicts, staged files, working-tree changes, and untracked files above an
AppKit-backed inline diff. A 16 MiB read-only preview and an explicit 64 MiB streamed view are available without
moving away from the workspace. Whole-file and structurally safe hunk staging are supported, but line staging is
intentionally absent; stale, conflicted, truncated, and rename/copy hunks cannot be applied. Branches checked out
in another linked worktree are labeled and cannot be switched in place. Destructive discard, untracked deletion,
and safe branch deletion require confirmation. Fetch, fast-forward-only pull, non-force push, commit, branch
creation/switching/tracking, and history follow familiar Git-client behavior.
