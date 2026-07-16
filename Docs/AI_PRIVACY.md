# SunShell AI privacy

AI is optional and uses API credentials supplied by the user. SunShell has no bundled AI account, proxy, analytics service, or cloud conversation store.

## Data that can be sent

Only content explicitly attached in the AI inspector is included in a request:

- selected terminal text;
- a snapshot of workspace notes;
- a user-selected local UTF-8 text file;
- a user-selected remote UTF-8 text file.

Before sending, attachments are visible as removable context chips. ANSI control sequences are removed, binary files are rejected, each attachment is limited to 32 KB, and the attachment total is limited to 64 KB. Existing messages in the selected AI conversation are also sent so replies retain conversational context.

SunShell does not automatically send terminal history, host addresses, usernames, directories, environment variables, recordings, connection profiles, SFTP listings, passwords, private keys, or Keychain data.

## Storage and actions

Provider keys are referenced by opaque IDs and stored in SunShell's encrypted local vault by default or in macOS Keychain by choice. Conversation history is written atomically with mode 0600 under Application Support and remains separate from workspaces, templates, recordings, and default exports.

The assistant cannot execute commands or call application tools. A command code block can be inserted only after a user click; SunShell removes trailing newlines so insertion does not press Return. Saving a snippet or appending notes also requires an explicit confirmation.
