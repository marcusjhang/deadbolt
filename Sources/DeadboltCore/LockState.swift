import Foundation

/// The persisted lock state. Absent state means unlocked.
public enum LockState: String, Codable, Sendable, Equatable {
    case locked
    case unlocked
}

/// A point-in-time view of the lock state, including the timed-lock deadline
/// (if any) and the apps selected for the session. `lockedUntil` and `apps`
/// are set only when the lock was taken as a timed app-lock session.
public struct LockSnapshot: Equatable, Sendable {
    public let state: LockState
    public let lockedUntil: Date?
    public let apps: [String]

    public init(state: LockState, lockedUntil: Date? = nil, apps: [String] = []) {
        self.state = state
        self.lockedUntil = lockedUntil
        self.apps = apps
    }
}

/// Persists the lock state in the state directory so it survives process
/// restarts. A missing state file means unlocked.
public struct LockStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var stateFileURL: URL {
        directory.appendingPathComponent("state.json")
    }

    public func read() throws -> LockState {
        try readSnapshot().state
    }

    public func readSnapshot() throws -> LockSnapshot {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else {
            return LockSnapshot(state: .unlocked, lockedUntil: nil)
        }
        let data = try Data(contentsOf: stateFileURL)
        let container = try DeadboltJSON.decoder.decode(StateContainer.self, from: data)
        return LockSnapshot(
            state: container.state,
            lockedUntil: container.lockedUntil,
            apps: container.apps ?? []
        )
    }

    public func write(_ state: LockState, lockedUntil: Date? = nil, apps: [String] = []) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let container = StateContainer(state: state, lockedUntil: lockedUntil, apps: apps)
        let data = try DeadboltJSON.encoder.encode(container)
        try data.write(to: stateFileURL, options: .atomic)
    }

    public func remove() throws {
        guard FileManager.default.fileExists(atPath: stateFileURL.path) else { return }
        try FileManager.default.removeItem(at: stateFileURL)
    }
}

private struct StateContainer: Codable {
    let state: LockState
    let lockedUntil: Date?
    let apps: [String]?
}

/// Pure lock/unlock decision logic, hardware-independent for testability.
public enum LockMachine {
    /// Returns the enrolled key (if any) that a currently attached device
    /// matches by stable fingerprint.
    public static func attachedKey(
        devices: [USBDeviceIdentity],
        keys: [KeyRecord]
    ) -> KeyRecord? {
        let attached = Set(devices.map(\.fingerprint))
        return keys.first { attached.contains($0.fingerprint) }
    }

    public static func canUnlock(
        devices: [USBDeviceIdentity],
        keys: [KeyRecord]
    ) -> Bool {
        attachedKey(devices: devices, keys: keys) != nil
    }

    /// Unlock is possible only when an enrolled key is attached and any timed
    /// lock has elapsed (or no timed lock was taken).
    public static func canUnlock(
        devices: [USBDeviceIdentity],
        keys: [KeyRecord],
        lockedUntil: Date?,
        now: Date
    ) -> Bool {
        guard !timedLockActive(lockedUntil: lockedUntil, now: now) else { return false }
        return attachedKey(devices: devices, keys: keys) != nil
    }

    /// Whether a timed lock is still in force at `now`.
    public static func timedLockActive(lockedUntil: Date?, now: Date) -> Bool {
        guard let lockedUntil else { return false }
        return now < lockedUntil
    }

    /// Whole minutes remaining until a timed lock elapses, rounded up, or nil
    /// when no timed lock is active.
    public static func remainingMinutes(lockedUntil: Date?, now: Date) -> Int? {
        guard let lockedUntil, now < lockedUntil else { return nil }
        let seconds = lockedUntil.timeIntervalSince(now)
        return max(Int(ceil(seconds / 60.0)), 1)
    }
}

/// A timed app-lock session ends on its own: once the deadline passes the lock
/// and its enforcement are over, and the persisted state can be normalized to
/// unlocked. Explicit (untimed) locks never expire.
public enum LockSession {
    /// Whether a timed lock's deadline has passed at `now`.
    public static func isExpired(_ snapshot: LockSnapshot, now: Date) -> Bool {
        guard snapshot.state == .locked, let lockedUntil = snapshot.lockedUntil else {
            return false
        }
        return now >= lockedUntil
    }

    /// The state that is actually in force at `now`.
    public static func effectiveState(_ snapshot: LockSnapshot, now: Date) -> LockState {
        isExpired(snapshot, now: now) ? .unlocked : snapshot.state
    }

    /// The snapshot with an elapsed session (or a stale unlocked snapshot)
    /// cleared, ready to be persisted.
    public static func normalized(_ snapshot: LockSnapshot, now: Date) -> LockSnapshot {
        guard snapshot.state == .locked, !isExpired(snapshot, now: now) else {
            return LockSnapshot(state: .unlocked)
        }
        return snapshot
    }

    /// The apps enforced for this session: the persistent block list plus the
    /// apps selected when the session started, without duplicates.
    public static func enforcedApps(blockList: BlockList, snapshot: LockSnapshot) -> [String] {
        var apps = blockList.apps
        for app in snapshot.apps where !apps.contains(app) {
            apps.append(app)
        }
        return apps
    }

    /// Trims, drops empty entries, and de-duplicates an app selection while
    /// preserving the user's order.
    public static func normalizeApps(_ apps: [String]) -> [String] {
        var normalized: [String] = []
        for app in apps {
            let trimmed = app.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !normalized.contains(trimmed) else { continue }
            normalized.append(trimmed)
        }
        return normalized
    }
}

public enum LockGuardError: Error, Equatable, CustomStringConvertible {
    case locked(operation: String)

    public var description: String {
        switch self {
        case .locked(let operation):
            return "\(operation) is not allowed while locked; unlock with your enrolled key first"
        }
    }
}

/// Refuses changes that could end a lock without the enrolled key: changing
/// keys, resetting state, or removing entries from the block list. A timed
/// session whose deadline has passed no longer locks anything.
public enum LockGuard {
    public static func requireUnlocked(
        _ store: LockStore,
        for operation: String,
        now: Date = Clock.now()
    ) throws {
        let snapshot = try store.readSnapshot()
        if LockSession.effectiveState(snapshot, now: now) == .locked {
            throw LockGuardError.locked(operation: operation)
        }
    }
}
