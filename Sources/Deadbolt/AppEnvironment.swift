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
            executablePath: CommandLine.arguments.first ?? "deadboltctl",
            stateDirectory: stateDirectory,
            hostsPath: hostsPath,
            runner: runner
        )
    }

    static func makeController() -> DeadboltController {
        DeadboltController(
            stateDirectory: StateDirectory.resolve(),
            hostsPath: HostsPath.resolve(
                explicit: nil,
                environment: ProcessInfo.processInfo.environment
            ),
            deviceSource: resolveDeviceSource(),
            terminator: SystemAppTerminator(),
            helperStatus: { launchAgentManager().status() }
        )
    }
}
