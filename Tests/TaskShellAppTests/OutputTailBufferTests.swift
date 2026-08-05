import AppKit
import Foundation
import Testing
@testable import TaskShellApp
import TaskShellCore

@Test func outputTailBufferKeepsRecentBytesAcrossWrapAround() {
    var buffer = OutputTailBuffer(capacity: 8)
    buffer.append(Data("abcdef".utf8))
    #expect(buffer.count == 6)
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "abcdef")

    buffer.append(Data("ghij".utf8))
    #expect(buffer.count == 8)
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "cdefghij")

    buffer.append(Data("kl".utf8))
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "efghijkl")
}

@Test func outputTailBufferHandlesOversizedAppends() {
    var buffer = OutputTailBuffer(capacity: 4)
    buffer.append(Data("0123456789".utf8))
    #expect(buffer.count == 4)
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "6789")

    buffer.append(Data("ab".utf8))
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "89ab")
}

@Test func outputTailBufferSuffixCrossesTheSeam() {
    var buffer = OutputTailBuffer(capacity: 6)
    buffer.append(Data("abcdef".utf8))
    buffer.append(Data("gh".utf8))
    #expect(String(decoding: buffer.suffix(4), as: UTF8.self) == "efgh")
    #expect(String(decoding: buffer.suffix(100), as: UTF8.self) == "cdefgh")
    #expect(buffer.suffix(0).isEmpty)
}

@Test func outputTailBufferAcceptsSlicesAndRemovesAll() {
    var buffer = OutputTailBuffer(capacity: 16)
    let bytes: [UInt8] = Array("hello world".utf8)
    buffer.append(bytes[6...])
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "world")

    buffer.removeAll()
    #expect(buffer.isEmpty)
    #expect(buffer.suffix(8).isEmpty)

    buffer.append(bytes[0..<5])
    #expect(String(decoding: buffer.contents, as: UTF8.self) == "hello")
}

@Test func boundedProcessOutputCaptureDrainsAndKeepsOnlyTheTail() throws {
    let capture = BoundedProcessOutputCapture(capacity: 8)
    try capture.pipe.fileHandleForWriting.write(contentsOf: Data("abcdefghijkl".utf8))
    capture.closeParentWriter()

    #expect(String(decoding: capture.finish(), as: UTF8.self) == "efghijkl")
}

@MainActor
@Test func appearanceChangeSetIsolatesOpacityFromFontPaletteAndScrollback() {
    var base = TerminalAppearanceProfile.default
    base.backgroundOpacity = 0.8
    let previous = AppliedTerminalAppearance(
        profile: base, fontDelta: 0, isDark: true, nativeOpaque: false
    )

    // Mid-range opacity tick: SwiftUI-only, no native work at all.
    var opacityTick = base
    opacityTick.backgroundOpacity = 0.75
    let tick = AppliedTerminalAppearance(
        profile: opacityTick, fontDelta: 0, isDark: true, nativeOpaque: false
    )
    #expect(TerminalAppearance.changeSet(from: previous, to: tick).isEmpty)

    // Crossing the opaque boundary touches native opacity only.
    var opaque = base
    opaque.backgroundOpacity = 1
    let boundary = AppliedTerminalAppearance(
        profile: opaque, fontDelta: 0, isDark: true, nativeOpaque: true
    )
    #expect(TerminalAppearance.changeSet(from: previous, to: boundary) == [.nativeOpacity])

    // Font-only change does not touch colors or scrollback.
    var bigger = base
    bigger.fontSize += 2
    let font = AppliedTerminalAppearance(
        profile: bigger, fontDelta: 0, isDark: true, nativeOpaque: false
    )
    #expect(TerminalAppearance.changeSet(from: previous, to: font) == [.font])

    // Scrollback change is isolated.
    var scroll = base
    scroll.scrollbackLines += 1_000
    let scrollback = AppliedTerminalAppearance(
        profile: scroll, fontDelta: 0, isDark: true, nativeOpaque: false
    )
    #expect(TerminalAppearance.changeSet(from: previous, to: scrollback) == [.scrollback])

    // No previous state applies everything.
    #expect(TerminalAppearance.changeSet(from: nil, to: previous) == .all)

    // Identical state applies nothing.
    #expect(TerminalAppearance.changeSet(from: previous, to: previous).isEmpty)

    // Legacy blur metadata is ignored by the terminal renderer.
    var blurred = base
    blurred.backgroundBlur = 0.5
    let blur = AppliedTerminalAppearance(
        profile: blurred, fontDelta: 0, isDark: true, nativeOpaque: false
    )
    #expect(TerminalAppearance.changeSet(from: previous, to: blur).isEmpty)
}

@MainActor
@Test func effectiveBackgroundBlurRequiresTranslucentCanvasAndAccessibilityPermission() {
    let expected = !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    #expect(TerminalAppearance.effectiveBackgroundBlurEnabled(
        true,
        backgroundOpacity: 0.6
    ) == expected)
    #expect(!TerminalAppearance.effectiveBackgroundBlurEnabled(
        true,
        backgroundOpacity: 1
    ))
    #expect(!TerminalAppearance.effectiveBackgroundBlurEnabled(
        false,
        backgroundOpacity: 0.6
    ))
}
