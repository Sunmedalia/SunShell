# Connection reliability

SunShell 1.0.1 classifies SSH failures before deciding whether to reconnect. DNS failures, timeouts, refused connections, and unexpected transport closure use the bounded delay sequence `1, 2, 4, 8, 15` seconds. Explicit disconnects, clean exits, authentication failures, host-key changes, invalid configuration, and proxy failures stop immediately.

The runtime keeps the same `TerminalSession` UUID and SwiftTerm view across an automatic reconnect. This preserves the visible scrollback and prevents a reconnect from replacing another tab's terminal. A recording remains open while a retry is pending and is finalized only after a terminal failure, explicit stop, or clean exit.

For OpenSSH, directory intent is appended as a structured remote command. It is interpreted only after authentication and then starts the remote login shell. A failed directory change prints a non-blocking warning rather than ending the session. Citadel sends the equivalent quoted command after its PTY channel opens.

Connection tests use the same transport-selection and authentication policy as an interactive session. OpenSSH launches without a shell and routes target, jump-host, passphrase, password, and first-use host-key prompts through the native AskPass UI. Citadel profiles perform a managed connect-and-disconnect check when supported, with the same compatibility fallback as the runtime. Tests enforce a hard timeout and cancellation. Their 64 KiB stderr tail exists in memory only for classification, and the diagnostic popover receives at most the final 2 KiB after AskPass markers are removed. Passwords and AskPass tokens are never included in reports.
