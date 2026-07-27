.PHONY: resolve build test lint-localizations app debug-app verify clean

resolve:
	swift package resolve

build:
	swift build

test: lint-localizations
	swift test --parallel

lint-localizations:
	swift Scripts/check-localizations.swift

app:
	./Scripts/package-app.sh release

debug-app:
	./Scripts/package-app.sh debug

# Dependency-free core verification remains useful on machines whose SwiftPM
# ManifestAPI is out of sync with swiftc (for example, partial CLT updates).
verify: lint-localizations
	rm -rf /tmp/taskshell-core && mkdir -p /tmp/taskshell-core
	swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx14.0 \
		-emit-module -emit-module-path /tmp/taskshell-core/TaskShellCore.swiftmodule \
		-emit-library -module-name TaskShellCore \
		Sources/TaskShellCore/*.swift -o /tmp/taskshell-core/libTaskShellCore.dylib
	swiftc -frontend -parse Sources/TaskShellApp/*.swift Sources/TaskShellCitadel/*.swift

clean:
	rm -rf .build
