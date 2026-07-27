import Foundation

/// One-shot latch for "this runtime has produced output since its last launch".
///
/// The PTY output handler runs for every chunk a session emits, so the
/// first-output bookkeeping it drives (clearing the startup queue, stamping the
/// first-output instant) has to cost nothing after the first chunk. Guarding on
/// observable registry state instead made every chunk take the observation
/// registrar lock for a call that could no longer do anything.
struct TerminalOutputGate {
    private(set) var sawFirstOutput = false

    /// Returns true exactly once per launch, for the first chunk of output.
    mutating func consume() -> Bool {
        if sawFirstOutput { return false }
        sawFirstOutput = true
        return true
    }

    /// Re-arms the latch so a relaunch or reconnect reports first output again.
    mutating func reset() { sawFirstOutput = false }
}
