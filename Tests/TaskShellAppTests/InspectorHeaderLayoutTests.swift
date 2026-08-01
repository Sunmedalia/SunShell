import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import TaskShellApp
import TaskShellCore

@MainActor
@Test func inspectorToolbarPixelsStayFixedForDifferentTitlesAndTextSizes() throws {
    let reference = try renderInspectorHeader(title: "Git", dynamicTypeSize: .medium)
    let cases: [(LocalizedStringKey, DynamicTypeSize)] = [
        ("Notes", .medium),
        ("工作区笔记", .medium),
        ("A much longer localized inspector title", .medium),
        ("Notes", .accessibility5)
    ]
    let referenceToolbar = try toolbarPixelData(reference)

    for (title, dynamicTypeSize) in cases {
        let image = try renderInspectorHeader(title: title, dynamicTypeSize: dynamicTypeSize)
        #expect(try toolbarPixelData(image) == referenceToolbar)
    }
}

@MainActor
private func renderInspectorHeader(
    title: LocalizedStringKey,
    dynamicTypeSize: DynamicTypeSize
) throws -> CGImage {
    let scale: CGFloat = 2
    let renderer = ImageRenderer(
        content: InspectorHeaderView(
            title: title,
            activePanel: .files,
            selectPanel: { _ in }
        )
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .frame(width: LayoutMetrics.inspectorIdeal, height: LayoutMetrics.tabBarHeight)
    )
    renderer.scale = scale
    return try #require(renderer.cgImage)
}

private func toolbarPixelData(_ image: CGImage) throws -> Data {
    let scale = CGFloat(image.width) / LayoutMetrics.inspectorIdeal
    let toolbarStart = Int((InspectorHeaderLayout.toolbarLeadingEdge * scale).rounded(.up))
    let cropRect = CGRect(
        x: toolbarStart,
        y: 0,
        width: image.width - toolbarStart,
        height: image.height
    )
    let cropped = try #require(image.cropping(to: cropRect))
    let provider = try #require(cropped.dataProvider)
    let providerData = try #require(provider.data)
    return providerData as Data
}
