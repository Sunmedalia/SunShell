import AppKit
import Foundation
import Testing
@testable import TaskShellApp

@Test func interactionMotionTokensStayWithinTheProductMotionBudget() {
    #expect((0.12...0.18).contains(SunShellMotionTokens.hoverIn))
    #expect((0.10...0.16).contains(SunShellMotionTokens.hoverOut))
    #expect((0.06...0.10).contains(SunShellMotionTokens.press))
    #expect((0.98...1).contains(SunShellMotionTokens.iconPressedScale))
    #expect((0.98...1).contains(SunShellMotionTokens.rowPressedScale))
}

@Test func appIconSourceAndRasterStayAtTheRequiredMasterSize() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let assets = root.appendingPathComponent("Assets", isDirectory: true)
    let largeSource = try String(
        contentsOf: assets.appendingPathComponent("SunShellIcon.svg"),
        encoding: .utf8
    )
    #expect(largeSource.contains("viewBox=\"0 0 1024 1024\""))
    #expect(largeSource.contains("terminal prompt"))

    let pngURL = assets.appendingPathComponent("SunShellIcon.png")
    let image = try #require(NSImage(contentsOf: pngURL))
    let representation = try #require(image.representations.first)
    #expect(representation.pixelsWide == 1024)
    #expect(representation.pixelsHigh == 1024)
}
