# Connection reliability

SunShell 1.0.1 classifies SSH failures before deciding whether to reconnect. DNS failures, timeouts, refused connections, and unexpected transport closure use the bounded delay sequence `1, 2, 4, 8, 15` seconds. Explicit disconnects, clean exits, authentication failures, host-key changes, invalid configuration, and proxy failures stop immediately.

The runtime keeps the same `TerminalSession` UUID and SwiftTerm view across an automatic reconnect. This preserves the visible scrollback and prevents a reconnect from replacing another tab's terminal. A recording remains open while a retry is pending and is finalized only after a terminal failure, explicit stop, or clean exit.

For OpenSSH, directory intent is appended as a structured remote command. It is interpreted only after authentication and then starts the remote login shell. A failed directory change prints a non-blocking warning rather than ending the session. Citadel sends the equivalent quoted command after its PTY channel opens.

Connection tests launch `/usr/bin/ssh` without a shell, use a single password prompt, enforce a hard timeout, and can be cancelled. Their bounded stderr tail exists in memory only for classification and the diagnostic popover. Passwords and AskPass tokens are never included in reports.
