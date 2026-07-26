import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func linkPolicyOpensWebAndMailDirectly() {
    #expect(TerminalLinkPolicy.decision(for: "https://example.com/path") ==
        .open(URL(string: "https://example.com/path") ?? URL(fileURLWithPath: "/")))
    #expect(TerminalLinkPolicy.decision(for: "HTTP://EXAMPLE.COM") ==
        .open(URL(string: "HTTP://EXAMPLE.COM") ?? URL(fileURLWithPath: "/")))
    #expect(TerminalLinkPolicy.decision(for: "mailto:dev@example.com") ==
        .open(URL(string: "mailto:dev@example.com") ?? URL(fileURLWithPath: "/")))
}

@Test func linkPolicyConfirmsEveryOtherScheme() {
    for link in ["file:///etc/passwd", "ssh://evil.example", "x-custom://payload",
                 "javascript:alert(1)"] {
        guard case .confirm = TerminalLinkPolicy.decision(for: link) else {
            Issue.record("Expected confirmation for \(link)")
            continue
        }
    }
}

@Test func linkPolicyRejectsUnparseableLinks() {
    #expect(TerminalLinkPolicy.decision(for: "not a url at all") == .reject)
    #expect(TerminalLinkPolicy.decision(for: "") == .reject)
    // Scheme-less input never reaches a handler silently.
    #expect(TerminalLinkPolicy.decision(for: "example.com") == .reject)
}

@Test func pastePolicyConfirmsMultilineAndOversizedOnly() {
    let single = TerminalPastePolicy.assess("ls -la", warningEnabled: true)
    #expect(!single.needsConfirmation)
    #expect(single.lineCount == 1)

    let multi = TerminalPastePolicy.assess("rm -rf /tmp/x\necho done", warningEnabled: true)
    #expect(multi.needsConfirmation)
    #expect(multi.lineCount == 2)

    let carriage = TerminalPastePolicy.assess("a\rb", warningEnabled: true)
    #expect(carriage.needsConfirmation)

    let oversized = TerminalPastePolicy.assess(
        String(repeating: "x", count: TerminalPastePolicy.warningByteThreshold + 1),
        warningEnabled: true
    )
    #expect(oversized.needsConfirmation)

    let disabled = TerminalPastePolicy.assess("a\nb", warningEnabled: false)
    #expect(!disabled.needsConfirmation)
}

@Test func pastePolicyFlattensToOneEditableLine() {
    let flattened = TerminalPastePolicy.flattenedToOneLine("cd /tmp\n  ls -la  \n\necho hi")
    #expect(flattened == "cd /tmp ls -la echo hi")
    #expect(!flattened.contains { $0.isNewline })
}
