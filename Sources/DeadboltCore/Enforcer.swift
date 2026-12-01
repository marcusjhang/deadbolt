import Foundation

/// The outcome of an enforcement run.
public struct EnforcementResult: Equatable, Sendable {
    public enum HostsAction: String, Equatable, Sendable {
        case applied
        case cleared
        case skipped
    }

    public let hostsAction: HostsAction
    public let domains: Int
    public let appsTerminated: Int
    public let dryRun: Bool

    public init(hostsAction: HostsAction, domains: Int, appsTerminated: Int, dryRun: Bool) {
        self.hostsAction = hostsAction
        self.domains = domains
        self.appsTerminated = appsTerminated
        self.dryRun = dryRun
    }
}

/// Applies or clears enforcement for a lock snapshot. A locked, unexpired
/// session blocks domains and terminates the apps selected for the session plus
/// the apps on the persistent block list; an unlocked or elapsed session clears
/// the hosts block. `--dry-run` reports the would-be actions without changing
/// anything.
///
/// App termination is attempted even when the hosts file cannot be written, so
/// a non-root process still enforces apps; the hosts error is rethrown after the
/// apps have been handled.
public enum Enforcer {
    public static func run(
        snapshot: LockSnapshot,
        blockList: BlockList,
        hostsBlocker: HostsBlocker?,
        terminator: AppTerminator,
        dryRun: Bool,
        now: Date
    ) throws -> EnforcementResult {
        switch LockSession.effectiveState(snapshot, now: now) {
        case .locked:
            var hostsError: Error?
            if !dryRun, let hostsBlocker {
                do {
                    try hostsBlocker.apply(domains: blockList.domains)
                } catch {
                    hostsError = error
                }
            }
            let blockedApps = try terminator.blockedRunningApps(
                bundleIdentifiers: Set(
                    LockSession.enforcedApps(blockList: blockList, snapshot: snapshot)
                )
            )
            var terminationError: Error?
            if !dryRun {
                for app in blockedApps {
                    do {
                        try terminator.terminate(app)
                    } catch {
                        // One stubborn app must not leave the rest running.
                        if terminationError == nil { terminationError = error }
                    }
                }
            }
            if let hostsError { throw hostsError }
            if let terminationError { throw terminationError }
            return EnforcementResult(
                hostsAction: hostsBlocker == nil ? .skipped : .applied,
                domains: blockList.domains.count,
                appsTerminated: blockedApps.count,
                dryRun: dryRun
            )
        case .unlocked:
            if !dryRun, let hostsBlocker {
                try hostsBlocker.clear()
            }
            return EnforcementResult(
                hostsAction: hostsBlocker == nil ? .skipped : .cleared,
                domains: 0,
                appsTerminated: 0,
                dryRun: dryRun
            )
        }
    }
}
