import XCTest
@testable import DeadboltCore

final class EnforcerTests: XCTestCase {
    private func makeTempHosts(content: String = "") throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("deadbolt-enforce-\(UUID().uuidString)")
            .path
        try content.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    func testFakeTerminatorReportsBlockedRunningApps() throws {
        let terminator = FakeAppTerminator(running: [
            RunningApp(bundleIdentifier: "com.apple.Safari", name: "Safari"),
            RunningApp(bundleIdentifier: "com.apple.Mail", name: "Mail"),
        ])
        let blocked = try terminator.blockedRunningApps(bundleIdentifiers: ["com.apple.Safari"])
        XCTAssertEqual(blocked.map(\.bundleIdentifier), ["com.apple.Safari"])
    }

    func testFakeTerminatorRecordsTerminations() throws {
        let terminator = FakeAppTerminator(running: [
            RunningApp(bundleIdentifier: "com.apple.Safari", name: "Safari"),
        ])
        let blocked = try terminator.blockedRunningApps(bundleIdentifiers: ["com.apple.Safari"])
        for app in blocked { try terminator.terminate(app) }
        XCTAssertEqual(terminator.terminated.map(\.bundleIdentifier), ["com.apple.Safari"])
    }

    func testEnforceLockedAppliesHostsAndTerminates() throws {
        let path = try makeTempHosts(content: "# keep\n127.0.0.1 localhost\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let terminator = FakeAppTerminator(running: [
            RunningApp(bundleIdentifier: "com.apple.Safari", name: "Safari"),
        ])

        let report = try Enforcer.run(
            snapshot: LockSnapshot(state: .locked),
            blockList: BlockList(domains: ["example.com"], apps: ["com.apple.Safari"]),
            hostsBlocker: HostsBlocker(hostsPath: path),
            terminator: terminator,
            dryRun: false,
            now: Date()
        )

        XCTAssertEqual(report.hostsAction, .applied)
        XCTAssertEqual(report.appsTerminated, 1)
        XCTAssertEqual(terminator.terminated.count, 1)
        XCTAssertTrue(try read(path).contains(HostsBlocker.startMarker))
    }

    func testEnforceLockedDryRunChangesNothing() throws {
        let path = try makeTempHosts(content: "# keep\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let terminator = FakeAppTerminator(running: [
            RunningApp(bundleIdentifier: "com.apple.Safari", name: "Safari"),
        ])

        let report = try Enforcer.run(
            snapshot: LockSnapshot(state: .locked),
            blockList: BlockList(domains: ["example.com"], apps: ["com.apple.Safari"]),
            hostsBlocker: HostsBlocker(hostsPath: path),
            terminator: terminator,
            dryRun: true,
            now: Date()
        )

        XCTAssertEqual(report.hostsAction, .applied)
        XCTAssertEqual(report.appsTerminated, 1)
        XCTAssertTrue(terminator.terminated.isEmpty)
        XCTAssertFalse(try read(path).contains(HostsBlocker.startMarker))
    }

    func testEnforceKeepsTerminatingAfterOneTerminationThrowsThenRethrows() throws {
        let terminator = FailingTerminator(
            running: [
                RunningApp(bundleIdentifier: "com.example.One", name: "One"),
                RunningApp(bundleIdentifier: "com.example.Two", name: "Two"),
                RunningApp(bundleIdentifier: "com.example.Three", name: "Three"),
            ],
            failing: "com.example.One"
        )

        XCTAssertThrowsError(
            try Enforcer.run(
                snapshot: LockSnapshot(state: .locked),
                blockList: BlockList(apps: [
                    "com.example.One", "com.example.Two", "com.example.Three",
                ]),
                hostsBlocker: nil,
                terminator: terminator,
                dryRun: false,
                now: Date()
            )
        ) { error in
            XCTAssertEqual(error as? TerminateFailure, .refused("com.example.One"))
        }
        XCTAssertEqual(
            terminator.terminated.map(\.bundleIdentifier),
            ["com.example.Two", "com.example.Three"]
        )
    }

    func testEnforceUnlockedClearsHosts() throws {
        let path = try makeTempHosts(content: "# keep\n127.0.0.1 localhost\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        let blocker = HostsBlocker(hostsPath: path)
        try blocker.apply(domains: ["example.com"])
        XCTAssertTrue(try read(path).contains(HostsBlocker.startMarker))

        let report = try Enforcer.run(
            snapshot: LockSnapshot(state: .unlocked),
            blockList: BlockList(domains: ["example.com"]),
            hostsBlocker: blocker,
            terminator: FakeAppTerminator(running: []),
            dryRun: false,
            now: Date()
        )

        XCTAssertEqual(report.hostsAction, .cleared)
        XCTAssertFalse(try read(path).contains(HostsBlocker.startMarker))
        XCTAssertTrue(try read(path).contains("127.0.0.1 localhost"))
    }
}

enum TerminateFailure: Error, Equatable {
    case refused(String)
}

/// A terminator that fails on one selected app so the remaining apps can be
/// observed after the throw.
final class FailingTerminator: AppTerminator {
    let running: [RunningApp]
    let failing: String
    private(set) var terminated: [RunningApp] = []

    init(running: [RunningApp], failing: String) {
        self.running = running
        self.failing = failing
    }

    func runningApps() throws -> [RunningApp] {
        running
    }

    func blockedRunningApps(bundleIdentifiers: Set<String>) throws -> [RunningApp] {
        running.filter { bundleIdentifiers.contains($0.bundleIdentifier) }
    }

    func terminate(_ app: RunningApp) throws {
        guard app.bundleIdentifier != failing else {
            throw TerminateFailure.refused(app.bundleIdentifier)
        }
        terminated.append(app)
    }
}
