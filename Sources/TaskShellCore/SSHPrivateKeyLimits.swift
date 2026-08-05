import Foundation

public enum SSHPrivateKeyLimits {
    public static let maximumBytes = 1_048_576

    /// Reads at most one byte beyond the limit so callers can reject an
    /// oversized or concurrently replaced key without first loading it all.
    public static func readKey(at url: URL) throws -> Data {
        let resolved = url.resolvingSymlinksInPath()
        let attributes = try FileManager.default.attributesOfItem(
            atPath: resolved.path
        )
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw TaskShellError.processFailed(
                String(localized: "The private key is not a regular file.")
            )
        }
        if let size = attributes[.size] as? NSNumber,
           size.uint64Value > UInt64(maximumBytes) {
            throw TaskShellError.processFailed(
                String(localized: "The private key is too large.")
            )
        }
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else {
            throw TaskShellError.processFailed(
                String(localized: "The private key is too large.")
            )
        }
        return data
    }
}
