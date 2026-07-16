# SunShell interface design

SunShell uses a compact native macOS visual language for developers who keep several local and remote tasks visible at once. System typography handles navigation and controls, SF Mono handles machine-readable values, and the terminal continues to use the configured Ghostty font and theme.

The application shell is flat and shadow-free. Light mode uses cool white and blue-gray surfaces; dark mode uses graphite-blue surfaces. Thin separators establish hierarchy without gray overlays. Sidebar and Inspector backgrounds remain opaque, while configured transparency is limited to the terminal surface.

The compact focus rail is reserved for the selected workspace. Tabs use an underline and pane headers use their normal active surface; terminal canvases never receive a full-height colored rail. Status colors are semantic: green for connected, orange for transient work, and red for blocked or failed states. Motion is limited to short selection and panel transitions and is disabled when Reduce Motion is active.

Dragging a tab over another tab briefly activates the destination without ending the drag. Each terminal pane then exposes four edge targets; releasing beside a specific pane composes the complete source tab on that exact edge, while continuing to hold permits free movement between targets. A split pane's grip can be dragged back to the tab bar to restore it as a normal tab without restarting its runtime. The same composition actions are also available from the tab context menu.

Controls retain keyboard focus, VoiceOver labels, and native behavior. UI reconstruction, hovering, resizing, Settings, and Inspector changes must never replace a runtime-owned SwiftTerm view or restart its PTY.
