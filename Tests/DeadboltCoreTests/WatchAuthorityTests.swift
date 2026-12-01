import XCTest
@testable import DeadboltCore

/// Service-level coverage for the helper authority: an explicit lock lives in
/// the state directory, not in the menu-bar process, and only the arrival of
/// the enrolled key ends it. A non-enrolled device never does, and a timed
/// session always runs to its deadline.
final class WatchAuthorityTests: XCTestCase {
    private var directory: URL!
    private var store: LockStore!
    private var terminator: FakeAppTerminator!
    private var clock: TestClock!
    private var hostsPath: String!
    private let start = Clock.parseRFC3339("2026-03-01T00:00:00Z")!
    private let enrolledDevice = USBDeviceIdentity(
        vendorID: 1234, productID: 5678, serialNumber: "ABC123456789"
    )
    private let otherDevice = USBDeviceIdentity(
        vendorID: 1234, productID: 5678, serialNumber: "OTHER-SERIAL-99"
    )

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deadbolt-watch-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = LockStore(directory: directory)
        clock = TestClock(start)
        hostsPath = directory.appendingPathComponent("hosts").path
        FileManager.default.createFile(atPath: hostsPath, contents: Data("# keep\n".utf8))
        terminator = FakeAppTerminator(running: [])
        try KeyRegistry(directory: directory).enroll(
            KeyRecord(
                fingerprint: enrolledDevice.fingerprint,
                tier: .A,
                label: "Key",
                createdAt: start
            )
        )
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var hosts: String {
        (try? String(contentsOfFile: hostsPath, encoding: .utf8)) ?? ""
    }

    private func makeEngine(devices: [USBDeviceIdentity]) -> WatchEngine {
        WatchEngine(
            stateDirectory: directory,
            hostsPath: hostsPath,
            deviceSource: FixtureDeviceSource(devices: devices),
            terminator: terminator,
            now: { self.clock.now }
        )
    }

    private func makeController(devices: [USBDeviceIdentity]) -> DeadboltController {
        DeadboltController(
            stateDirectory: directory,
            hostsPath: hostsPath,
            deviceSource: FixtureDeviceSource(devices: devices),
            terminator: terminator,
            now: { self.clock.now }
        )
    }

    // MARK: - Persisted, UI-independent lock

    func testExplicitLockSurvivesAnAppRelaunch() throws {
        let controller = makeController(devices: [])
        XCTAssertEqual(controller.lock(), .locked)

        // A fresh controller is the menu-bar app relaunching. Merely existing,
        // even with the key attached, must not end the lock.
        let relaunched = makeController(devices: [enrolledDevice])
        XCTAssertEqual(relaunched.currentState(), .locked)
        XCTAssertEqual(relaunched.refresh().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
    }

    func testExplicitLockEndsOnlyOnEnrolledKeyArrival() throws {
        try BlockStore(directory: directory).save(BlockList(domains: ["example.com"]))
        try store.write(.locked)

        // Previous tick: no key. The helper installs the lock and its hosts block.
        XCTAssertEqual(try makeEngine(devices: []).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
        XCTAssertTrue(hosts.contains(HostsBlocker.startMarker))

        // A device that is not the enrolled key never ends it.
        XCTAssertEqual(try makeEngine(devices: [otherDevice]).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
        XCTAssertTrue(hosts.contains(HostsBlocker.startMarker))

        // The enrolled key arrives: the helper unlocks and clears enforcement.
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)
        XCTAssertEqual(try store.read(), .unlocked)
        XCTAssertFalse(hosts.contains(HostsBlocker.startMarker))
    }

    func testNonEnrolledDeviceNeverUnlocksAcrossRepeatedTicks() throws {
        try store.write(.locked)

        XCTAssertEqual(try makeEngine(devices: []).tick().state, .locked)
        XCTAssertEqual(try makeEngine(devices: [otherDevice]).tick().state, .locked)
        XCTAssertEqual(try makeEngine(devices: [otherDevice]).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
    }

    func testAKeyAlreadyAttachedAtHelperStartIsNotAnArrival() throws {
        try store.write(.locked)

        // No previous tick was observed, so the helper must not treat the
        // already-present key as an arrival.
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
    }

    func testExplicitLockTakenWhileTheKeyIsAlreadyAttachedNeedsANewArrival() throws {
        // A previous tick has already seen the key.
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)

        // Lock while the key is still plugged in (for example from the menu).
        try store.write(.locked)

        // No new arrival happened, so the helper must keep the lock.
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)
    }

    // MARK: - Timed sessions are never shortened

    func testTimedSessionKeepsItsDeadlineWhenTheKeyArrives() throws {
        let deadline = start.addingTimeInterval(30 * 60)
        try BlockStore(directory: directory).save(BlockList(apps: ["com.example.Chat"]))
        try store.write(.locked, lockedUntil: deadline, apps: ["com.example.Chat"])

        XCTAssertEqual(try makeEngine(devices: []).tick().state, .locked)
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .locked)

        let snapshot = try store.readSnapshot()
        XCTAssertEqual(snapshot.state, .locked)
        XCTAssertEqual(snapshot.lockedUntil, deadline)
        XCTAssertEqual(snapshot.apps, ["com.example.Chat"])

        // The session still ends on its deadline, not on the key.
        clock.advance(seconds: 30 * 60)
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)
        XCTAssertEqual(try store.read(), .unlocked)
    }

    // MARK: - Menu bar helper line

    func testMenuModelReportsTheInjectedHelperStatus() {
        let controller = DeadboltController(
            stateDirectory: directory,
            hostsPath: hostsPath,
            deviceSource: FixtureDeviceSource(devices: []),
            terminator: terminator,
            now: { self.clock.now },
            helperStatus: { LaunchAgentStatus(installed: true, loaded: true) }
        )
        XCTAssertEqual(controller.menuBarModel().helperText, "running")
    }

    // MARK: - Lock-on-removal interplay

    func testKeyArrivalUnlocksALockCreatedByKeyRemoval() throws {
        try ConfigStore(directory: directory).setLockOnKeyRemoval(true)

        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)
        XCTAssertEqual(try makeEngine(devices: []).tick().state, .locked)
        XCTAssertEqual(try store.read(), .locked)

        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)
        XCTAssertEqual(try store.read(), .unlocked)

        // Staying attached is not a repeated arrival.
        XCTAssertEqual(try makeEngine(devices: [enrolledDevice]).tick().state, .unlocked)
    }
}

/// A deterministic clock shared by the engine and the assertions.
private final class TestClock {
    private(set) var now: Date

    init(_ now: Date) {
        self.now = now
    }

    func advance(seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}
