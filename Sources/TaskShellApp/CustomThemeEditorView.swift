import AppKit
import SwiftUI
import TaskShellCore

struct CustomThemeEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CustomThemeConfiguration
    @State private var editingScheme = ColorScheme.light
    let onSave: (CustomThemeConfiguration) -> Void

    init(
        configuration: CustomThemeConfiguration,
        onSave: @escaping (CustomThemeConfiguration) -> Void
    ) {
        _draft = State(initialValue: configuration)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Custom theme")
                    .font(.title2.weight(.semibold))
                Text("Configure interface, terminal and ANSI colors for both appearances.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)

            Divider()

            Form {
                Section("Theme") {
                    TextField("Theme name", text: $draft.name)
                    Picker("Editing appearance", selection: $editingScheme) {
                        Text("Light").tag(ColorScheme.light)
                        Text("Dark").tag(ColorScheme.dark)
                    }
                    .pickerStyle(.segmented)
                    CustomThemePreview(configuration: draft, scheme: editingScheme)
                }

                CustomThemeVariantEditor(
                    variant: editingScheme == .dark ? $draft.dark : $draft.light
                )
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)

            Divider()

            HStack {
                Button("Reset to defaults") { draft = .default }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save theme") {
                    onSave(draft.normalized())
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 600, height: 680)
    }
}

private struct CustomThemeVariantEditor: View {
    @Binding var variant: CustomThemeConfiguration.Variant

    private let ansiColorNames = ["Red", "Green", "Yellow", "Blue", "Magenta", "Cyan"]

    var body: some View {
        Section("Interface colors") {
            colorGrid {
                themeColorPicker("Accent", keyPath: \.accent)
                themeColorPicker("Canvas", keyPath: \.canvas)
                themeColorPicker("Sidebar", keyPath: \.sidebar)
                themeColorPicker("Raised surface", keyPath: \.raised)
                themeColorPicker("Separator", keyPath: \.separator)
            }
        }

        Section("Terminal colors") {
            colorGrid {
                themeColorPicker("Background", keyPath: \.terminalBackground)
                themeColorPicker("Foreground", keyPath: \.terminalForeground)
                themeColorPicker("Selection", keyPath: \.terminalSelection)
            }
        }

        Section("ANSI colors") {
            colorGrid {
                ForEach(ansiColorNames.indices, id: \.self) { index in
                    ColorPicker(
                        LocalizedStringKey(ansiColorNames[index]),
                        selection: ansiColorBinding(index),
                        supportsOpacity: false
                    )
                }
            }
            Text("Bright ANSI colors are generated automatically from these six anchors.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func themeColorPicker(
        _ title: LocalizedStringKey,
        keyPath: WritableKeyPath<CustomThemeConfiguration.Variant, String>
    ) -> some View {
        ColorPicker(title, selection: colorBinding(keyPath), supportsOpacity: false)
    }

    private func colorBinding(
        _ keyPath: WritableKeyPath<CustomThemeConfiguration.Variant, String>
    ) -> Binding<Color> {
        Binding(
            get: {
                Color(nsColor: NSColor(terminalHex: variant[keyPath: keyPath]) ?? .systemPink)
            },
            set: { color in
                guard let value = Self.hex(NSColor(color)) else { return }
                variant[keyPath: keyPath] = value
            }
        )
    }

    private func ansiColorBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: {
                guard variant.ansiAnchors.indices.contains(index) else { return .pink }
                return Color(nsColor: NSColor(terminalHex: variant.ansiAnchors[index]) ?? .systemPink)
            },
            set: { color in
                guard variant.ansiAnchors.indices.contains(index),
                      let value = Self.hex(NSColor(color)) else { return }
                variant.ansiAnchors[index] = value
            }
        )
    }

    private func colorGrid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            alignment: .leading,
            spacing: 10,
            content: content
        )
    }

    private static func hex(_ color: NSColor) -> String? {
        guard let converted = color.usingColorSpace(.sRGB) else { return nil }
        let red = Int((converted.redComponent * 255).rounded())
        let green = Int((converted.greenComponent * 255).rounded())
        let blue = Int((converted.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

private struct CustomThemePreview: View {
    let configuration: CustomThemeConfiguration
    let scheme: ColorScheme

    var body: some View {
        let definition = configuration.normalized().definition
        let interface = definition.interfacePalette(for: scheme)
        let terminal = SunShellTheme(definition: definition).terminalTheme(for: scheme)

        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Label("SunShell", systemImage: "sun.max.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color(interface.accent))
                RoundedRectangle(cornerRadius: 4)
                    .fill(color(interface.raised))
                    .frame(height: 24)
                RoundedRectangle(cornerRadius: 4)
                    .fill(color(interface.raised))
                    .frame(height: 24)
            }
            .padding(12)
            .frame(width: 150)
            .background(color(interface.sidebar))

            VStack(alignment: .leading, spacing: 8) {
                Text("liuxun@sunshell ~ %")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(color(terminal.foreground))
                HStack(spacing: 3) {
                    ForEach(Array(terminal.palette.prefix(16).enumerated()), id: \.offset) { _, value in
                        color(value)
                    }
                }
                .frame(height: 12)
                .clipShape(RoundedRectangle(cornerRadius: 2))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color(terminal.background))
        }
        .frame(height: 92)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .stroke(color(interface.separator), lineWidth: 0.5)
        }
    }

    private func color(_ value: String) -> Color {
        Color(nsColor: NSColor(terminalHex: value) ?? .systemPink)
    }
}
