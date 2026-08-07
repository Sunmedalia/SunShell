import Foundation
import Testing
@testable import TaskShellApp

@Test func processUsageParserSortsCPUAndPreservesCommandNames() {
    let snapshot = ProcessUsageParser.parse(
        """
          42  2.5  1.2 S /usr/bin/python3
           7 91.4  0.4 R /Applications/Worker Process
         103 12.0  8.5 S node
        """,
        capturedAt: Date(timeIntervalSince1970: 10)
    )

    #expect(snapshot.processes.map(\.processID) == [7, 103, 42])
    #expect(snapshot.processes[0].command == "/Applications/Worker Process")
    #expect(snapshot.processes[0].displayName == "Worker Process")
    #expect(snapshot.totalCPUPercent == 105.9)
    #expect(snapshot.totalMemoryPercent == 10.1)
    #expect(snapshot.capturedAt == Date(timeIntervalSince1970: 10))
}

@Test func processUsageParserIgnoresMalformedAndNegativeRows() {
    let snapshot = ProcessUsageParser.parse(
        """
        header CPU MEM STATE COMMAND
        5 -2.0 -1.0 S daemon
        missing fields
        """
    )

    #expect(snapshot.processes.count == 1)
    #expect(snapshot.processes[0].cpuPercent == 0)
    #expect(snapshot.processes[0].memoryPercent == 0)
}

@Test func localProcessMonitorEmitsARealtimeSnapshot() async throws {
    let stream = ProcessUsageMonitor.snapshots(
        specification: ProcessUsageMonitor.localSpecification()
    )
    let snapshot = try await withThrowingTaskGroup(of: ProcessUsageSnapshot?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            throw ProcessUsageTestError.timeout
        }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return first
    }

    let value = try #require(snapshot)
    #expect(!value.processes.isEmpty)
    #expect(value.processes.allSatisfy { $0.processID > 0 })
}

private enum ProcessUsageTestError: Error {
    case timeout
}
