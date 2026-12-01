import Foundation

/// Pure watch-loop decision logic, hardware-independent for testability. The
/// watch loop applies enforcement for the resulting state.
///
/// Two transitions exist: locking when `lockOnKeyRemoval` is enabled and the
/// machine is unlocked with no enrolled key attached, and unlocking an
/// explicit (untimed) lock when the enrolled key *arrives*. A timed session is
/// never shortened by the key; it ends at its deadline.
public enum Watch {
    public static func nextState(
        current: LockState,
        lockOnKeyRemoval: Bool,
        attachedKey: Bool
    ) -> LockState {
        if current == .unlocked && lockOnKeyRemoval && !attachedKey {
            return .locked
        }
        return current
    }

    /// Session-aware evaluation: an elapsed timed lock ends on its own, a key
    /// arrival ends an explicit lock, and an unlocked machine locks when
    /// physical-switch mode is on and the key is absent.
    public static func nextState(
        snapshot: LockSnapshot,
        lockOnKeyRemoval: Bool,
        attachedKey: Bool,
        keyArrived: Bool = false,
        now: Date
    ) -> LockState {
        if LockSession.isExpired(snapshot, now: now) {
            return .unlocked
        }
        if snapshot.state == .locked {
            if snapshot.lockedUntil == nil, keyArrived {
                return .unlocked
            }
            return .locked
        }
        return nextState(
            current: .unlocked,
            lockOnKeyRemoval: lockOnKeyRemoval,
            attachedKey: attachedKey
        )
    }

    /// Whether the enrolled key is newly attached compared to the previous
    /// tick. A device that is not the enrolled key never counts.
    public static func keyArrived(current: String?, previous: String?) -> Bool {
        guard let current else { return false }
        return current != previous
    }
}

/// What the helper saw on its previous tick. Persisted so a helper restart
/// does not mistake an already-attached key for an arrival.
public struct WatchMemory: Codable, Equatable, Sendable {
    public let attachedKeyFingerprint: String?
    public let hasTicked: Bool

    public init(attachedKeyFingerprint: String? = nil, hasTicked: Bool = false) {
        self.attachedKeyFingerprint = attachedKeyFingerprint
        self.hasTicked = hasTicked
    }
}

public struct WatchMemoryStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public var memoryFileURL: URL {
        directory.appendingPathComponent("watch.json")
    }

    public func read() -> WatchMemory {
        guard
            let data = try? Data(contentsOf: memoryFileURL),
            let memory = try? DeadboltJSON.decoder.decode(WatchMemory.self, from: data)
        else {
            return WatchMemory()
        }
        return memory
    }

    public func write(_ memory: WatchMemory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DeadboltJSON.encoder.encode(memory).write(to: memoryFileURL, options: .atomic)
    }
}

public struct WatchResult: Equatable, Sendable {
    public let state: LockState
    public let hostsAction: EnforcementResult.HostsAction

    public init(state: LockState, hostsAction: EnforcementResult.HostsAction) {
        self.state = state
        self.hostsAction = hostsAction
    }
}

/// One tick of the authoritative watch loop, shared by the LaunchAgent helper
/// and the `deadboltctl watch` command. It owns the persisted lock state:
/// re-evaluates it, persists the transition, records the attached key for
/// arrival detection, and applies enforcement.
public struct WatchEngine {
    public let stateDirectory: URL
    public let hostsPath: String?
    public let deviceSource: DeviceSource
    public let terminator: AppTerminator
    private let clock: () -> Date

    public init(
        stateDirectory: URL,
        hostsPath: String?,
        deviceSource: DeviceSource,
        terminator: AppTerminator,
        now: @escaping () -> Date = { Clock.now() }
    ) {
        self.stateDirectory = stateDirectory
        self.hostsPath = hostsPath
        self.deviceSource = deviceSource
        self.terminator = terminator
        self.clock = now
    }

    @discardableResult
    public func tick() throws -> WatchResult {
        let now = clock()
        let store = LockStore(directory: stateDirectory)
        let snapshot = try store.readSnapshot()
        let lockOnKeyRemoval =
            (try? ConfigStore(directory: stateDirectory).lockOnKeyRemoval()) ?? false
        let keys = try KeyRegistry(directory: stateDirectory).load()
        let devices = try deviceSource.listDevices()
        let attachedFingerprint = LockMachine.attachedKey(devices: devices, keys: keys)?.fingerprint

        let memoryStore = WatchMemoryStore(directory: stateDirectory)
        let memory = memoryStore.read()
        let arrived = memory.hasTicked
            && Watch.keyArrived(
                current: attachedFingerprint,
                previous: memory.attachedKeyFingerprint
            )

        let nextState = Watch.nextState(
            snapshot: snapshot,
            lockOnKeyRemoval: lockOnKeyRemoval,
            attachedKey: attachedFingerprint != nil,
            keyArrived: arrived,
            now: now
        )
        let next = LockSnapshot(
            state: nextState,
            lockedUntil: nextState == .locked ? snapshot.lockedUntil : nil,
            apps: nextState == .locked ? snapshot.apps : []
        )
        if next != snapshot {
            try store.write(next.state, lockedUntil: next.lockedUntil, apps: next.apps)
        }

        let nextMemory = WatchMemory(
            attachedKeyFingerprint: attachedFingerprint,
            hasTicked: true
        )
        if nextMemory != memory {
            try memoryStore.write(nextMemory)
        }

        let blockList = try BlockStore(directory: stateDirectory).load()
        let report = try Enforcer.run(
            snapshot: next,
            blockList: blockList,
            hostsBlocker: hostsPath.map { HostsBlocker(hostsPath: $0) },
            terminator: terminator,
            dryRun: false,
            now: now
        )
        return WatchResult(state: next.state, hostsAction: report.hostsAction)
    }
}
