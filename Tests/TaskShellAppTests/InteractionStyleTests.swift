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

@Test func appIconRasterAndContainerKeepEveryRequiredSize() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let assets = root.appendingPathComponent("Assets", isDirectory: true)
    let pngURL = assets.appendingPathComponent("SunShellIcon.png")
    let image = try #require(NSImage(contentsOf: pngURL))
    let representation = try #require(image.representations.first)
    #expect(representation.pixelsWide == 1024)
    #expect(representation.pixelsHigh == 1024)

    let icns = try Data(contentsOf: assets.appendingPathComponent("SunShell.icns"))
    #expect(icns.starts(with: Data("icns".utf8)))
    let requiredChunks = [
        "icp4", "icp5", "ic07", "ic08", "ic09",
        "ic10", "ic11", "ic12", "ic13", "ic14"
    ]
    for chunk in requiredChunks {
        #expect(icns.range(of: Data(chunk.utf8)) != nil)
    }
}
