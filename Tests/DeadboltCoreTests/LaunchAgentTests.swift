import XCTest
@testable import DeadboltCore

final class LaunchAgentTests: XCTestCase {
    private var agentsDirectory: URL!
    private var runner: RecordingLaunchctlRunner!
    private let executablePath = "/opt/deadbolt/bin/deadboltctl"
    private let uid: uid_t = 501

    override func setUp() {
        super.setUp()
        agentsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("deadbolt-agents-\(UUID().uuidString)", isDirectory: true)
        runner = RecordingLaunchctlRunner()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: agentsDirectory)
        super.tearDown()
    }

    private func makeManager(
        stateDirectory: URL? = nil,
        hostsPath: String? = nil
    ) -> LaunchAgentManager {
        LaunchAgentManager(
            agentsDirectory: agentsDirectory,
            executablePath: executablePath,
            stateDirectory: stateDirectory,
            hostsPath: hostsPath,
            runner: runner,
            uid: uid
        )
    }

    private func plist() throws -> [String: Any] {
        let manager = makeManager()
        let data = try Data(contentsOf: manager.plistURL)
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(object as? [String: Any])
    }

    func testPlistRunsTheWatcherAtLoadAndKeepsItAlive() throws {
        let manager = makeManager()
        try manager.install()

        let contents = try plist()
        XCTAssertEqual(contents["Label"] as? String, "ai.deadbolt.watch")
        XCTAssertEqual(contents["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(contents["KeepAlive"] as? Bool, true)
        XCTAssertEqual(contents["ProgramArguments"] as? [String], [executablePath, "watch"])
        XCTAssertEqual(manager.plistURL.path, agentsDirectory.appendingPathComponent("ai.deadbolt.watch.plist").path)
    }

    func testPlistOmitsEnvironmentWhenNothingIsConfigured() throws {
        try makeManager().install()
        XCTAssertNil(try plist()["EnvironmentVariables"])
    }

    func testPlistPassesThroughOnlyConfiguredEnvironment() throws {
        let state = URL(fileURLWithPath: "/tmp/deadbolt-state", isDirectory: true)
        try makeManager(stateDirectory: state, hostsPath: "/tmp/deadbolt-hosts").install()
        let environment = try XCTUnwrap(try plist()["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(environment, [
            "DEADBOLT_STATE_DIR": state.path,
            "DEADBOLT_HOSTS_PATH": "/tmp/deadbolt-hosts",
        ])

        try makeManager(stateDirectory: state).install()
        let stateOnly = try XCTUnwrap(try plist()["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(stateOnly, ["DEADBOLT_STATE_DIR": state.path])
    }

    func testInstallWritesThePlistAndBootstrapsTheGuiDomain() throws {
        let manager = makeManager()
        try manager.install()

        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.plistURL.path))
        XCTAssertEqual(runner.calls, [
            ["bootout", "gui/501/ai.deadbolt.watch"],
            ["bootstrap", "gui/501", manager.plistURL.path],
        ])
        XCTAssertEqual(manager.status().state, "running")
    }

    func testInstallIsIdempotent() throws {
        let manager = makeManager()
        try manager.install()
        try manager.install()

        XCTAssertEqual(runner.calls.filter { $0.first == "bootstrap" }.count, 2)
        XCTAssertEqual(runner.calls.filter { $0.first == "bootout" }.count, 2)
        XCTAssertEqual(manager.status().state, "running")
    }

    func testUninstallRemovesThePlistAndIsIdempotent() throws {
        let manager = makeManager()
        try manager.install()
        try manager.uninstall()

        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.plistURL.path))
        XCTAssertEqual(manager.status().state, "not installed")
        XCTAssertNoThrow(try manager.uninstall())
        XCTAssertEqual(manager.status().state, "not installed")
    }

    func testStatusDistinguishesNotInstalledInstalledAndRunning() throws {
        let manager = makeManager()
        XCTAssertEqual(
            manager.status(),
            LaunchAgentStatus(installed: false, loaded: false)
        )

        try manager.install()
        runner.loaded = false
        XCTAssertEqual(
            manager.status(),
            LaunchAgentStatus(installed: true, loaded: false)
        )

        runner.loaded = true
        XCTAssertEqual(
            manager.status(),
            LaunchAgentStatus(installed: true, loaded: true)
        )
    }

    func testAgentsDirectoryHonorsEnvironmentOverride() {
        let override = LaunchAgentPaths.agentsDirectory(
            environment: ["DEADBOLT_LAUNCH_AGENTS_DIR": "/tmp/deadbolt-launch-agents"],
            home: URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        )
        XCTAssertEqual(override.path, "/tmp/deadbolt-launch-agents")

        let fallback = LaunchAgentPaths.agentsDirectory(
            environment: [:],
            home: URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        )
        XCTAssertEqual(fallback.path, "/Users/tester/Library/LaunchAgents")
    }
}

/// Records launchctl invocations and models the loaded/unloaded state without
/// ever launching a real process.
final class RecordingLaunchctlRunner: LaunchctlRunner {
    private(set) var calls: [[String]] = []
    var loaded = false

    func run(_ arguments: [String]) throws -> LaunchctlResult {
        calls.append(arguments)
        switch arguments.first {
        case "bootstrap":
            loaded = true
            return LaunchctlResult(status: 0, output: "")
        case "bootout":
            loaded = false
            return LaunchctlResult(status: 0, output: "")
        case "print":
            return LaunchctlResult(status: loaded ? 0 : 3, output: "")
        default:
            return LaunchctlResult(status: 0, output: "")
        }
    }
}
