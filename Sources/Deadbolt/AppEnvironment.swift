import DeadboltCore
import Foundation

/// Resolves the app's runtime dependencies from the environment. All of the
/// interesting logic lives in DeadboltCore; this is just wiring.
enum AppEnvironment {
    static func resolveDeviceSource() -> DeviceSource {
        if let path = ProcessInfo.processInfo.environment["DEADBOLT_FAKE_DEVICES"],
           !path.isEmpty,
           let source = try? FixtureDeviceSource(contentsOf: URL(fileURLWithPath: path)) {
            return source
        }
        return SystemDeviceSource()
    }

    static func launchAgentManager() -> LaunchAgentManager {
        let environment = ProcessInfo.processInfo.environment
        let runner: LaunchctlRunner
        if let path = environment["DEADBOLT_LAUNCHCTL"], !path.isEmpty {
            runner = SystemLaunchctlRunner(executablePath: path)
        } else {
            runner = SystemLaunchctlRunner()
        }
        let stateDirectory = environment["DEADBOLT_STATE_DIR"].flatMap { value in
            value.isEmpty ? nil : URL(fileURLWithPath: value, isDirectory: true)
        }
        let hostsPath = environment["DEADBOLT_HOSTS_PATH"].flatMap { $0.isEmpty ? nil : $0 }
        return LaunchAgentManager(
            agentsDirectory: LaunchAgentPaths.agentsDirectory(environment: environment),
            executablePath: Bundle.main.executablePath
                ?? CommandLine.arguments.first
                ?? "deadboltctl",
            stateDirectory: stateDirectory,
            hostsPath: hostsPath,
            runner: runner
        )
    }

    static func makeController() -> DeadboltController {
        let helperStatus = LaunchAgentStatusCache(manager: launchAgentManager())
        return DeadboltController(
            stateDirectory: StateDirectory.resolve(),
            hostsPath: HostsPath.resolve(
                explicit: nil,
                environment: ProcessInfo.processInfo.environment
            ),
            deviceSource: resolveDeviceSource(),
            terminator: SystemAppTerminator(),
            helperStatus: { helperStatus.status() }
        )
    }
}

/// Caches the launchd query for a short while so the menu's two-second refresh
/// does not spawn `launchctl` on every tick.
private final class LaunchAgentStatusCache {
    private let manager: LaunchAgentManager
    private let maxAge: TimeInterval
    private var cached: LaunchAgentStatus?
    private var checkedAt: Date?

    init(manager: LaunchAgentManager, maxAge: TimeInterval = 15) {
        self.manager = manager
        self.maxAge = maxAge
    }

    func status() -> LaunchAgentStatus {
        let now = Date()
        if let cached, let checkedAt, now.timeIntervalSince(checkedAt) < maxAge {
            return cached
        }
        let status = manager.status()
        cached = status
        checkedAt = now
        return status
    }
}
