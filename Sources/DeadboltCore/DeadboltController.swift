import Foundation

/// Orchestrates lock/unlock, timed app-lock sessions, watch evaluation, and
/// menu state for the menu-bar app. Holds the injected dependencies (device
/// source, state directory, hosts path, terminator, clock) so the SwiftUI layer
/// stays a thin view over this logic.
public struct DeadboltController {
    public let stateDirectory: URL
    public let hostsPath: String
    public let deviceSource: DeviceSource
    public let terminator: AppTerminator
    private let clock: () -> Date
    private let helperStatus: () -> LaunchAgentStatus

    public init(
        stateDirectory: URL,
        hostsPath: String,
        deviceSource: DeviceSource,
        terminator: AppTerminator,
        now: @escaping () -> Date = { Clock.now() },
        helperStatus: @escaping () -> LaunchAgentStatus = {
            LaunchAgentStatus(installed: false, loaded: false)
        }
    ) {
        self.stateDirectory = stateDirectory
        self.hostsPath = hostsPath
        self.deviceSource = deviceSource
        self.terminator = terminator
        self.clock = now
        self.helperStatus = helperStatus
    }

    /// The current persisted lock snapshot, including any timed-lock deadline
    /// and session apps.
    public func currentSnapshot() -> LockSnapshot {
        (try? LockStore(directory: stateDirectory).readSnapshot())
            ?? LockSnapshot(state: .unlocked)
    }

    /// The lock state actually in force now; an elapsed timed session is over.
    public func currentState() -> LockState {
        LockSession.effectiveState(currentSnapshot(), now: clock())
    }

    /// Builds the menu-bar model from the current state and attached devices.
    public func menuBarModel() -> MenuBarModel {
        let now = clock()
        let snapshot = LockSession.normalized(currentSnapshot(), now: now)
        return MenuBarModel(
            deviceSource: deviceSource,
            registry: KeyRegistry(directory: stateDirectory),
            state: snapshot.state,
            lockedUntil: snapshot.lockedUntil,
            now: now,
            sessionApps: snapshot.apps,
            availableApps: availableApps(),
            helperStatus: helperStatus()
        )
    }

    /// Running apps offered in the menu-bar picker, excluding Deadbolt itself.
    /// Apps are de-duplicated by bundle identifier so the picker's identity is
    /// stable even when an app has several running instances.
    public func availableApps() -> [RunningApp] {
        let apps = (try? terminator.runningApps()) ?? []
        var seen = Set<String>()
        return apps
            .filter { $0.bundleIdentifier != Deadbolt.bundleIdentifier }
            .filter { seen.insert($0.bundleIdentifier).inserted }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Re-evaluates the watch loop once, ends an elapsed timed session, and
    /// re-applies enforcement. Enforcement runs on every refresh, not only when
    /// the state changes, so a blocked app that is relaunched during a lock is
    /// terminated again on the next tick.
    @discardableResult
    public func refresh() -> MenuBarModel {
        let now = clock()
        let store = LockStore(directory: stateDirectory)
        let snapshot = (try? store.readSnapshot()) ?? LockSnapshot(state: .unlocked)
        let lockOnKeyRemoval =
            (try? ConfigStore(directory: stateDirectory).lockOnKeyRemoval()) ?? false
        let keys = (try? KeyRegistry(directory: stateDirectory).load()) ?? []
        let devices = (try? deviceSource.listDevices()) ?? []
        let attached = LockMachine.attachedKey(devices: devices, keys: keys) != nil

        let nextState = Watch.nextState(
            snapshot: snapshot,
            lockOnKeyRemoval: lockOnKeyRemoval,
            attachedKey: attached,
            now: now
        )
        let next = LockSnapshot(
            state: nextState,
            lockedUntil: nextState == .locked ? snapshot.lockedUntil : nil,
            apps: nextState == .locked ? snapshot.apps : []
        )
        if next != snapshot {
            try? store.write(next.state, lockedUntil: next.lockedUntil, apps: next.apps)
        }
        if next.state == .locked || next != snapshot {
            enforce(next, now: now)
        }
        return menuBarModel()
    }

    /// Starts a timed app-lock session: persists the deadline and selected
    /// apps, locks, and immediately terminates the selected apps.
    @discardableResult
    public func startTimedSession(minutes: Int, apps: [String]) -> LockState {
        let apps = LockSession.normalizeApps(apps)
        guard minutes > 0, !apps.isEmpty else { return currentState() }

        let now = clock()
        let lockedUntil = now.addingTimeInterval(TimeInterval(minutes * 60))
        do {
            try LockStore(directory: stateDirectory)
                .write(.locked, lockedUntil: lockedUntil, apps: apps)
        } catch {
            return currentState()
        }
        enforce(LockSnapshot(state: .locked, lockedUntil: lockedUntil, apps: apps), now: now)
        return .locked
    }

    /// Locks the system with an explicit (untimed) lock and applies
    /// enforcement. Enforcement is best-effort: a non-writable hosts file
    /// leaves the lock set without failing.
    @discardableResult
    public func lock() -> LockState {
        let now = clock()
        try? LockStore(directory: stateDirectory).write(.locked)
        enforce(LockSnapshot(state: .locked), now: now)
        return currentState()
    }

    /// Unlocks the system when an enrolled key is attached, or when a timed
    /// session has already elapsed, clearing enforcement. Does nothing
    /// otherwise.
    @discardableResult
    public func unlock() -> LockState {
        let now = clock()
        let store = LockStore(directory: stateDirectory)
        let snapshot = (try? store.readSnapshot()) ?? LockSnapshot(state: .unlocked)

        if LockSession.effectiveState(snapshot, now: now) == .unlocked {
            try? store.write(.unlocked)
            enforce(LockSnapshot(state: .unlocked), now: now)
            return .unlocked
        }
        guard menuBarModel().unlockEnabled else { return currentState() }
        try? store.write(.unlocked)
        enforce(LockSnapshot(state: .unlocked), now: now)
        return .unlocked
    }

    private func enforce(_ snapshot: LockSnapshot, now: Date) {
        let blockList = (try? BlockStore(directory: stateDirectory).load()) ?? BlockList()
        _ = try? Enforcer.run(
            snapshot: snapshot,
            blockList: blockList,
            hostsBlocker: HostsBlocker(hostsPath: hostsPath),
            terminator: terminator,
            dryRun: false,
            now: now
        )
    }
}
