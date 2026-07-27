# Terminal performance and engine evaluation

SunShell currently keeps one SwiftTerm view and emulator per live leaf. Local
and OpenSSH sessions use SwiftTerm's local-process path; Citadel injects SSH
channel bytes into a managed SwiftTerm view. The transport boundary remains
unchanged by terminal rendering work.

## Reproducible workloads

Run these commands inside a SunShell terminal while recording the
`com.sunshell.app` points-of-interest track in Instruments:

```sh
python3 Scripts/terminal-benchmark.py --mode ansi --bytes 104857600
python3 Scripts/terminal-benchmark.py --mode scrollback --bytes 104857600
python3 Scripts/terminal-benchmark.py --mode tui --frames 2000 --rows 40 --columns 120
```

Measure release builds with Metal on and off. Record elapsed throughput, p95
main-thread gaps, resident memory before/after, and the durations of
`TerminalFeed`, `PacerDrain`, `ResizeFreeze`, and `ResizeCommit`. Repeat window,
split, sidebar, and dock-preview resizing with at least 50,000 scrollback
lines. During a resize gesture there must be no `PTYResize`; releasing the
gesture produces at most one when the final row or column count changed.

## Current optimization policy

- SwiftTerm 1.15 is the minimum version because its Metal renderer bounds
  buffer-pool growth and handles glyph-atlas overflow.
- Normal shells use per-row persistent Metal buffers. Alternate-screen TUI
  applications use per-frame aggregated buffers.
- Interactive echo bypasses the output queue when it is small. Sustained
  output remains ordered, runs in bounded main-thread slices, and applies
  producer backpressure instead of monopolizing the run loop.
- Terminal grids stay fixed during interactive layout. The view is clipped
  without scaling glyphs and reflows once at the final size.

## Ghostty feasibility gate

Ghostty uses dedicated terminal I/O and render threads, an optimized parser,
and a Metal renderer. A production migration is intentionally blocked until
one engine can serve every SunShell transport rather than shipping divergent
local and managed terminal behavior.

Evaluate these paths against a pinned Ghostty revision:

1. A full `libghostty` surface for local and OpenSSH child processes.
2. `libghostty-vt` plus a SunShell renderer accepting Citadel channel bytes.

Stop the spike if the public embedding API cannot inject externally managed
PTY bytes. Proceed to a migration proposal only if one path also preserves
recording callbacks, resize events, paste policy, OSC/link handling, session
restoration, themes, and local/OpenSSH/Citadel behavior. Compare the workloads
above on the same machine and require no regression in input latency, bulk
throughput, memory stability, or accessibility before replacing SwiftTerm.

### Current result

The gate is currently **no-go** for a production engine change. The published
full-surface header owns surface/command lifecycle but has no external terminal
byte-feed function that Citadel can use. `libghostty-vt` accepts terminal data,
but deliberately does not provide the renderer/window integration, so adopting
it would first require SunShell to implement and maintain a separate renderer.
No Ghostty dependency or dual-engine user setting should be added until that
API boundary changes.

References:

- <https://ghostty.org/docs/about>
- <https://raw.githubusercontent.com/ghostty-org/ghostty/main/include/ghostty.h>
