# Repository Guidelines

## Project Structure & Module Organization

SunShell is a Swift 6 package targeting macOS 14+. Production code is split by responsibility under `Sources/`:

- `TaskShellCore/`: dependency-light models, persistence, SSH configuration, recording, and security primitives.
- `TaskShellApp/`: the SwiftUI/AppKit application, terminal runtime, and bundled localized resources.
- `TaskShellCitadel/`: the Citadel/NIOSSH transport adapter; keep Citadel-specific APIs isolated here.
- `TaskShellAskPass/`: the small credential-helper executable.

Unit tests mirror targets in `Tests/TaskShellCoreTests/` and `Tests/TaskShellAppTests/`. Shell-based integration checks live in `Tests/Integration/`. App metadata is in `Config/`, icons in `Assets/`, packaging scripts in `Scripts/`, and design/architecture notes in `Docs/`.

## Build, Test, and Development Commands

- `swift package resolve`: resolve the versions pinned in `Package.resolved`.
- `swift run SunShell`: build and launch the development executable.
- `make build`: compile all package targets.
- `make test`: run XCTest suites in parallel.
- `bash Tests/Integration/open-ssh-forwarding.sh`: exercise OpenSSH forwarding behavior.
- `make app`: create and ad-hoc sign `dist/SunShell.app`.
- `make verify`: parse app sources and compile the dependency-free core when SwiftPM tooling is unavailable.
- `swiftlint lint --strict --config .swiftlint.yml`: enforce the repository lint rules.

Run `make test` and SwiftLint before submitting changes. UI tests and signed packaging require a full Xcode installation.

## Coding Style & Naming Conventions

Use four-space indentation and standard Swift API design: `UpperCamelCase` for types, `lowerCamelCase` for methods and properties, and descriptive enum cases. Match filenames to their primary type or feature (for example, `ConnectionTester.swift`). Avoid force casts, force tries, and force unwraps; SwiftLint rejects them. Keep core domain logic out of views and preserve the transport boundary defined in `Docs/ARCHITECTURE.md`.

## Testing Guidelines

Tests use XCTest. Name test files `*Tests.swift` and test methods `test...`, with behavior-focused names. Add regression coverage beside the affected target. Changes to forwarding must also pass the integration script. The project does not mandate a numeric coverage threshold, but new logic should cover success, failure, and migration or recovery paths where applicable.

## Commit & Pull Request Guidelines

History follows short imperative Conventional Commit subjects such as `feat: add ...`, `fix: restore ...`, and `chore: ...`. Keep each commit focused. Pull requests should explain user-visible behavior, list verification commands, link relevant issues, and include screenshots or recordings for UI changes. Call out persistence-schema, credential-handling, localization, or dependency changes explicitly; never commit secrets, private keys, or generated `.build/` and `dist/` contents.
