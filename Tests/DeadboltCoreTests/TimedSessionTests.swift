import XCTest
@testable import DeadboltCore

/// Deterministic coverage for timed app-lock sessions: starting a session
/// terminates the selected apps, an active session keeps terminating matching
/// relaunches, and an elapsed session ends enforcement on its own.
final class TimedSessionTests: XCTestCase {
    private var directory: URL!
    private var clock: FakeClock!
    private var terminator: FakeAppTerminator!
    private var controller: DeadboltController!
    private var hostsPath: String!
    private let start = Clock.parseRFC3339("2026-01-01T00:00:00Z")!
    private let chat = RunningApp(bundleIdentifier: "com.example.Chat", name: "Chat")
    private let safari = RunningApp(bundleIdentifier: "com.apple.Safari", name: "Safari")

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deadbolt-session-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        hostsPath = directory.appendingPathComponent("hosts").path
        FileManager.default.createFile(atPath: hostsPath, contents: Data("# keep\n".utf8))

        let clock = FakeClock(start)
        self.clock = clock
        terminator = FakeAppTerminator(running: [chat, safari])
        controller = DeadboltController(
            stateDirectory: directory,
            hostsPath: hostsPath,
            deviceSource: FixtureDeviceSource(devices: []),
            terminator: terminator,
            now: { clock.now }
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var hosts: String {
        (try? String(contentsOfFile: hostsPath, encoding: .utf8)) ?? ""
    }

    private func snapshot() throws -> LockSnapshot {
        try LockStore(directory: directory).readSnapshot()
    }

    private func seconds(_ value: TimeInterval) -> Date {
        start.addingTimeInterval(value)
    }

    // MARK: - Starting a session

    func testStartingSessionLocksAndTerminatesSelectedApps() throws {
        let state = controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])

        XCTAssertEqual(state, .locked)
        XCTAssertEqual(try snapshot().state, .locked)
        XCTAssertEqual(try snapshot().lockedUntil, seconds(30 * 60))
        XCTAssertEqual(try snapshot().apps, ["com.example.Chat"])
        XCTAssertEqual(terminator.terminated.map(\.bundleIdentifier), ["com.example.Chat"])
        XCTAssertTrue(hosts.contains(HostsBlocker.startMarker))
        XCTAssertEqual(controller.menuBarModel().remainingMinutes, 30)
    }

    func testStartingSessionRejectsEmptyDurationAndKeepsState() throws {
        XCTAssertEqual(controller.startTimedSession(minutes: 0, apps: ["com.example.Chat"]), .unlocked)
        XCTAssertEqual(try snapshot().state, .unlocked)
        XCTAssertTrue(terminator.terminated.isEmpty)
    }

    func testStartingSessionRejectsAnEmptyAppSelection() throws {
        XCTAssertEqual(controller.startTimedSession(minutes: 30, apps: []), .unlocked)
        XCTAssertEqual(try snapshot().state, .unlocked)
        XCTAssertTrue(terminator.terminated.isEmpty)
    }

    func testStartingSessionNormalizesApps() throws {
        controller.startTimedSession(
            minutes: 30,
            apps: [" com.example.Chat ", "", "com.example.Chat", "com.apple.Safari"]
        )
        XCTAssertEqual(try snapshot().apps, ["com.example.Chat", "com.apple.Safari"])
        XCTAssertEqual(
            Set(terminator.terminated.map(\.bundleIdentifier)),
            ["com.example.Chat", "com.apple.Safari"]
        )
    }

    // MARK: - Active session

    func testActiveSessionTerminatesRelaunchedAppOnEveryRefresh() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        XCTAssertEqual(terminator.terminated.count, 1)

        // The first kill succeeded: the app is gone from the running set.
        terminator.running = [safari]
        clock.advance(seconds: 2)
        XCTAssertEqual(controller.refresh().state, .locked)
        XCTAssertEqual(terminator.terminated.count, 1)

        // The user relaunches it while the session is active.
        terminator.running = [safari, chat]
        clock.advance(seconds: 2)
        let model = controller.refresh()
        XCTAssertEqual(model.state, .locked)
        XCTAssertEqual(terminator.terminated.count, 2)

        // Unselected apps are never touched.
        XCTAssertEqual(terminator.terminated.filter { $0 == safari }.count, 0)
    }

    func testActiveSessionStaysLockedJustBeforeTheDeadline() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        clock.advance(seconds: 30 * 60 - 1)

        let model = controller.refresh()
        XCTAssertEqual(model.state, .locked)
        XCTAssertEqual(model.remainingMinutes, 1)
        XCTAssertTrue(model.timedLockActive)
        XCTAssertEqual(try snapshot().state, .locked)
    }

    func testUnlockWithoutKeyStaysLockedDuringAnActiveSession() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        XCTAssertEqual(controller.unlock(), .locked)
        XCTAssertEqual(try snapshot().state, .locked)
    }

    // MARK: - Expired session

    func testExpiredSessionEndsLockAndEnforcement() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        clock.advance(seconds: 30 * 60)

        let model = controller.refresh()
        XCTAssertEqual(model.state, .unlocked)
        XCTAssertFalse(model.timedLockActive)
        XCTAssertNil(model.remainingTimeString)

        XCTAssertEqual(try snapshot().state, .unlocked)
        XCTAssertNil(try snapshot().lockedUntil)
        XCTAssertTrue(try snapshot().apps.isEmpty)
        XCTAssertFalse(hosts.contains(HostsBlocker.startMarker))
        XCTAssertTrue(hosts.contains("# keep"))
        XCTAssertEqual(terminator.terminated.count, 1)
    }

    func testRelaunchAfterExpiryIsNotTerminated() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        clock.advance(seconds: 30 * 60)
        XCTAssertEqual(controller.refresh().state, .unlocked)

        terminator.running = [chat]
        clock.advance(seconds: 60)
        XCTAssertEqual(controller.refresh().state, .unlocked)
        XCTAssertEqual(terminator.terminated.count, 1)
    }

    func testExpiredSessionUnlocksWithoutTheKey() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        clock.advance(seconds: 31 * 60)

        XCTAssertEqual(controller.unlock(), .unlocked)
        XCTAssertEqual(try snapshot().state, .unlocked)
    }

    func testLockGuardAllowsChangesOnceTheTimedSessionHasExpired() throws {
        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        let store = LockStore(directory: directory)

        XCTAssertThrowsError(try LockGuard.requireUnlocked(store, for: "reset", now: clock.now))
        clock.advance(seconds: 30 * 60)
        XCTAssertNoThrow(try LockGuard.requireUnlocked(store, for: "reset", now: clock.now))
    }

    // MARK: - Explicit (untimed) locks are unchanged

    func testExplicitLockNeverExpiresAndKeepsEnforcing() throws {
        try BlockStore(directory: directory).save(BlockList(apps: ["com.example.Chat"]))
        XCTAssertEqual(controller.lock(), .locked)

        clock.advance(seconds: 10 * 60 * 60)
        terminator.running = [chat]
        let model = controller.refresh()
        XCTAssertEqual(model.state, .locked)
        XCTAssertEqual(terminator.terminated.count, 2)
        XCTAssertNil(try snapshot().lockedUntil)
    }

    // MARK: - Menu bar selection data

    func testMenuModelExposesRunningAppsAndSessionApps() throws {
        terminator.running = [chat, safari, chat]
        let model = controller.menuBarModel()
        XCTAssertEqual(model.availableApps.map(\.bundleIdentifier).sorted(), ["com.apple.Safari", "com.example.Chat"])
        XCTAssertTrue(model.sessionApps.isEmpty)

        controller.startTimedSession(minutes: 30, apps: ["com.example.Chat"])
        let locked = controller.menuBarModel()
        XCTAssertEqual(locked.sessionApps, ["com.example.Chat"])
    }

    // MARK: - Enforcer expiry semantics

    func testEnforcerTreatsAnExpiredSessionAsUnlocked() throws {
        let snapshot = LockSnapshot(
            state: .locked,
            lockedUntil: seconds(30 * 60),
            apps: ["com.example.Chat"]
        )
        let report = try Enforcer.run(
            snapshot: snapshot,
            blockList: BlockList(apps: ["com.apple.Safari"]),
            hostsBlocker: HostsBlocker(hostsPath: hostsPath),
            terminator: terminator,
            dryRun: false,
            now: seconds(30 * 60)
        )

        XCTAssertEqual(report.hostsAction, .cleared)
        XCTAssertEqual(report.appsTerminated, 0)
        XCTAssertTrue(terminator.terminated.isEmpty)
        XCTAssertFalse(hosts.contains(HostsBlocker.startMarker))
    }

    func testEnforcerEnforcesUnionOfBlockListAndSessionApps() throws {
        let snapshot = LockSnapshot(
            state: .locked,
            lockedUntil: seconds(30 * 60),
            apps: ["com.example.Chat"]
        )
        let report = try Enforcer.run(
            snapshot: snapshot,
            blockList: BlockList(apps: ["com.apple.Safari"]),
            hostsBlocker: HostsBlocker(hostsPath: hostsPath),
            terminator: terminator,
            dryRun: false,
            now: seconds(60)
        )

        XCTAssertEqual(report.hostsAction, .applied)
        XCTAssertEqual(report.appsTerminated, 2)
        XCTAssertEqual(
            Set(terminator.terminated.map(\.bundleIdentifier)),
            ["com.example.Chat", "com.apple.Safari"]
        )
    }

    func testEnforcerSkipsHostsWhenNoBlockerIsConfigured() throws {
        let report = try Enforcer.run(
            snapshot: LockSnapshot(state: .locked, apps: ["com.example.Chat"]),
            blockList: BlockList(),
            hostsBlocker: nil,
            terminator: terminator,
            dryRun: false,
            now: start
        )

        XCTAssertEqual(report.hostsAction, .skipped)
        XCTAssertEqual(report.appsTerminated, 1)
        XCTAssertEqual(hosts, "# keep\n")
    }
}

/// A deterministic clock shared by the controller and the assertions.
private final class FakeClock {
    private(set) var now: Date

    init(_ now: Date) {
        self.now = now
    }

    func advance(seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}
