# SunShell interface design

SunShell uses a compact native macOS visual language for developers who keep several local and remote tasks visible at once. System typography handles navigation and controls, SF Mono handles machine-readable values, and the terminal continues to use the configured Ghostty font and theme.

The application shell is flat and shadow-free. Light mode uses cool white and blue-gray surfaces; dark mode uses graphite-blue surfaces. Thin separators establish hierarchy without gray overlays. Sidebar and Inspector backgrounds remain opaque, while configured transparency is limited to the terminal surface.

The signature focus rail is a two-point cyan line shared by the selected workspace, tab, and terminal pane. Status colors are semantic: green for connected, orange for transient work, and red for blocked or failed states. Motion is limited to short selection and panel transitions and is disabled when Reduce Motion is active.

Controls retain keyboard focus, VoiceOver labels, and native behavior. UI reconstruction, hovering, resizing, Settings, and Inspector changes must never replace a runtime-owned SwiftTerm view or restart its PTY.
