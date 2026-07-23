import AppKit

extension NSColor {
    convenience init?(terminalHex value: String, alpha: Double = 1) {
        let hex = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let raw = Int(hex, radix: 16) else { return nil }
        self.init(
            srgbRed: CGFloat((raw >> 16) & 255) / 255,
            green: CGFloat((raw >> 8) & 255) / 255,
            blue: CGFloat(raw & 255) / 255,
            alpha: alpha
        )
    }
}
