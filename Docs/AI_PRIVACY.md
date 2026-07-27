# SunShell AI privacy

AI is optional and uses API credentials supplied by the user. SunShell has no bundled AI account, proxy, analytics service, or cloud conversation store.

## Sidebar AI data that can be sent

The existing Sidebar AI assistant remains read-only. Only content explicitly
attached in the AI inspector is included in one of its requests:

- selected terminal text;
- a snapshot of workspace notes;
- a user-selected local UTF-8 text file;
- a user-selected remote UTF-8 text file.

Before sending, attachments are visible as removable context chips. ANSI control sequences are removed, binary files are rejected, each attachment is limited to 32 KB, and the attachment total is limited to 64 KB. Existing messages in the selected AI conversation are also sent so replies retain conversational context.

Sidebar AI does not automatically send terminal history, host addresses,
usernames, directories, environment variables, recordings, connection
profiles, SFTP listings, passwords, private keys, or Keychain data.

## Sidebar AI Agent mode data that can be sent

The Sidebar AI composer has an explicit Agent mode backed by SunShell Native.
It is separate from the read-only assistant behavior. The first Agent-mode
prompt binds an Agent context to the current AI conversation and the currently
selected terminal; later prompts reuse that context without an Agent picker.
It can send the selected provider:

- the user's Agent prompts and earlier canonical Agent messages;
- `AGENTS.md` and `CLAUDE.md` files automatically discovered between the Git
  root and selected working directory, with a per-file limit of 32 KiB and a
  combined limit of 128 KiB and 25% of the configured model window; symbolic
  links at these automatically discovered instruction-file paths are skipped;
- files the model chooses to read through the bounded `read` or `search` tools;
- bounded directory listings, command output, tool errors, and file-change
  results produced during the Agent session;
- structured summaries created when the context is compacted.

The composer and target bar show whether Assistant or Agent mode is active, the
provider, and the terminal target. Agent mode uses full tool availability with
on-request approval: workspace edits can proceed, while shell commands and
access outside the selected working root ask first. Project instruction files
and tool output are labeled as untrusted context. Native model requests and
provider API keys always originate on this Mac, including when tools operate
over SSH. API keys are never sent to the SSH host.

## Storage and actions

Provider keys are referenced by opaque IDs and stored in SunShell's encrypted local vault by default or in macOS Keychain by choice. Conversation history is written atomically with mode 0600 under Application Support and remains separate from workspaces, templates, recordings, and default exports.

The Sidebar AI **assistant mode** cannot execute commands or call application tools. A
command code block can be inserted only after a user click; SunShell removes
trailing newlines so insertion does not press Return. Saving a snippet or
appending notes also requires an explicit confirmation.

Sidebar AI Agent sessions use a separate mode-0600 append-only JSONL record
under Application Support. Records contain prompts, model messages, project
context snapshots, tool inputs/results, queue changes, and compaction
checkpoints, but never plaintext credentials. Local and SSH filesystem access
is constrained by the selected sandbox. Writes use digest preconditions and
atomic replacement; interrupted tools are marked result-unknown and are never
replayed automatically.
