import XCTest
@testable import DeadboltCore

final class LockStateTests: XCTestCase {
    private var directory: URL!
    private var store: LockStore!
    private var registry: KeyRegistry!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deadbolt-lock-tests-\(UUID().uuidString)", isDirectory: true)
        store = LockStore(directory: directory)
        registry = KeyRegistry(directory: directory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testDefaultStateIsUnlocked() throws {
        XCTAssertEqual(try store.read(), .unlocked)
    }

    func testLockPersistsAcrossInstances() throws {
        try store.write(.locked)
        let fresh = LockStore(directory: directory)
        XCTAssertEqual(try fresh.read(), .locked)
    }

    func testUnlockRequiresMatchingAttachedKey() throws {
        let device = USBDeviceIdentity(
            vendorID: 1234, productID: 5678, serialNumber: "ABC123456789"
        )
        let key = KeyRecord(
            fingerprint: device.fingerprint,
            tier: .A,
            label: "Key",
            createdAt: Date()
        )
        try registry.enroll(key)

        XCTAssertTrue(LockMachine.canUnlock(devices: [device], keys: [key]))
        XCTAssertFalse(LockMachine.canUnlock(devices: [], keys: [key]))

        let other = USBDeviceIdentity(
            vendorID: 1234, productID: 5678, serialNumber: "DIFFERENT111"
        )
        XCTAssertFalse(LockMachine.canUnlock(devices: [other], keys: [key]))
    }

    func testTierBMismatchNeverMatches() throws {
        let enrolled = USBDeviceIdentity(volumeUUID: "11111111-2222-3333-4444-555555555555")
        let key = KeyRecord(fingerprint: enrolled.fingerprint, tier: .B, label: "Key", createdAt: Date())
        try registry.enroll(key)

        let different = USBDeviceIdentity(volumeUUID: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        XCTAssertFalse(LockMachine.canUnlock(devices: [different], keys: [key]))
        XCTAssertNil(LockMachine.attachedKey(devices: [different], keys: [key]))
    }

    func testTierCMismatchNeverMatches() throws {
        let enrolled = USBDeviceIdentity(vendorID: 1, productID: 2, containerID: "C0FFEE")
        let key = KeyRecord(fingerprint: enrolled.fingerprint, tier: .C, label: "Key", createdAt: Date())
        try registry.enroll(key)

        let different = USBDeviceIdentity(vendorID: 1, productID: 2, containerID: "DECAF")
        XCTAssertFalse(LockMachine.canUnlock(devices: [different], keys: [key]))
        XCTAssertNil(LockMachine.attachedKey(devices: [different], keys: [key]))
    }

    func testAttachedKeyNamesWhichKeyMatches() throws {
        let device = USBDeviceIdentity(
            vendorID: 1234, productID: 5678, serialNumber: "ABC123456789"
        )
        let key = KeyRecord(
            fingerprint: device.fingerprint, tier: .A, label: "Spare Drive", createdAt: Date()
        )
        try registry.enroll(key)

        let attached = LockMachine.attachedKey(devices: [device], keys: try registry.load())
        XCTAssertEqual(attached?.label, "Spare Drive")
    }

    func testResetClearsState() throws {
        try store.write(.locked)
        try registry.enroll(KeyRecord(fingerprint: "fp", tier: .A, label: "K", createdAt: Date()))

        try store.remove()
        try registry.removeAll()

        XCTAssertEqual(try store.read(), .unlocked)
        XCTAssertTrue(try registry.load().isEmpty)
    }

    func testStateDirectoryEnvironmentOverride() {
        let dir = URL(fileURLWithPath: "/tmp/override", isDirectory: true)
        let resolved = StateDirectory.resolve(environment: ["DEADBOLT_STATE_DIR": dir.path])
        XCTAssertEqual(resolved.path, dir.path)
    }

    func testStateDirectoryDefaultsWhenUnset() {
        let resolved = StateDirectory.resolve(environment: [:])
        XCTAssertTrue(resolved.path.hasSuffix("Library/Application Support/Deadbolt"))
    }

    // Changing keys, resetting, or loosening the block list while locked would
    // let a different USB device (or no device) end the lock.
    func testGuardAllowsChangesWhileUnlocked() throws {
        XCTAssertNoThrow(try LockGuard.requireUnlocked(store, for: "enroll"))
    }

    func testGuardRefusesChangesWhileLocked() throws {
        try store.write(.locked)
        XCTAssertThrowsError(try LockGuard.requireUnlocked(store, for: "enroll")) { error in
            XCTAssertEqual(error as? LockGuardError, .locked(operation: "enroll"))
        }
    }

    func testGuardRefusesChangesDuringTimedLock() throws {
        try store.write(.locked, lockedUntil: Date().addingTimeInterval(600))
        XCTAssertThrowsError(try LockGuard.requireUnlocked(store, for: "reset"))
    }
}
