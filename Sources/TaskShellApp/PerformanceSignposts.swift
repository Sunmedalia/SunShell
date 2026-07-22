import Foundation
import OSLog

enum PerformanceSignposts {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "com.sunshell.app",
        category: .pointsOfInterest
    )

    static func begin(_ name: StaticString) -> OSSignpostID {
        let identifier = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: identifier)
        return identifier
    }

    static func end(_ name: StaticString, _ identifier: OSSignpostID) {
        os_signpost(.end, log: log, name: name, signpostID: identifier)
    }

    static func event(_ name: StaticString, _ message: StaticString = "") {
        os_signpost(.event, log: log, name: name, "%{public}s", String(describing: message))
    }
}
