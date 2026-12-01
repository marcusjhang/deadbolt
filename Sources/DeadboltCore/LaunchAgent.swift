import Darwin
import Foundation

/// The result of one `launchctl` invocation.
public struct LaunchctlResult: Equatable, Sendable {
    public let status: Int32
    public let output: String

    public init(status: Int32, output: String) {
        self.status = status
        self.output = output
    }
}

/// Runs `launchctl` commands. Tests inject a fake so they never load, unload,
/// or query a real per-user agent.
public protocol LaunchctlRunner {
    func run(_ arguments: [String]) throws -> LaunchctlResult
}

/// The real runner, with the executable path injectable so e2e can point it at
/// a script instead of `/bin/launchctl`.
public struct SystemLaunchctlRunner: LaunchctlRunner {
    public let executablePath: String

    public init(executablePath: String = "/bin/launchctl") {
        self.executablePath = executablePath
    }

    public func run(_ arguments: [String]) throws -> LaunchctlResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return LaunchctlResult(
            status: process.terminationStatus,
            output: String(decoding: data, as: UTF8.self)
        )
    }
}

public enum LaunchAgentError: Error, CustomStringConvertible {
    case launchctlFailed(command: [String], status: Int32, output: String)

    public var description: String {
        switch self {
        case .launchctlFailed(let command, let status, let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return "launchctl \(command.joined(separator: " ")) failed (\(status))"
                + (detail.isEmpty ? "" : ": \(detail)")
        }
    }
}

/// Where the per-user LaunchAgent plist lives. `DEADBOLT_LAUNCH_AGENTS_DIR`
/// overrides the real `~/Library/LaunchAgents` for tests and e2e.
public enum LaunchAgentPaths {
    public static func agentsDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let directory = environment["DEADBOLT_LAUNCH_AGENTS_DIR"], !directory.isEmpty {
            return URL(fileURLWithPath: directory, isDirectory: true)
        }
        return home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }
}

/// The install state the menu bar reports: whether the plist exists and
/// whether launchd currently has the service loaded.
public struct LaunchAgentStatus: Equatable, Sendable {
    public let installed: Bool
    public let loaded: Bool

    public init(installed: Bool, loaded: Bool) {
        self.installed = installed
        self.loaded = loaded
    }

    public var state: String {
        if loaded { return "running" }
        return installed ? "not running" : "not installed"
    }
}

/// Writes and removes `ai.deadbolt.watch.plist` and loads it into the user's
/// GUI launchd domain, so the watch loop keeps enforcing independently of the
/// menu-bar app.
public struct LaunchAgentManager {
    public static let label = "ai.deadbolt.watch"

    public let agentsDirectory: URL
    public let executablePath: String
    public let stateDirectory: URL?
    public let hostsPath: String?
    public let runner: LaunchctlRunner
    public let uid: uid_t

    public init(
        agentsDirectory: URL,
        executablePath: String,
        stateDirectory: URL? = nil,
        hostsPath: String? = nil,
        runner: LaunchctlRunner = SystemLaunchctlRunner(),
        uid: uid_t = getuid()
    ) {
        self.agentsDirectory = agentsDirectory
        self.executablePath = executablePath
        self.stateDirectory = stateDirectory
        self.hostsPath = hostsPath
        self.runner = runner
        self.uid = uid
    }

    public var plistURL: URL {
        agentsDirectory.appendingPathComponent("\(Self.label).plist")
    }

    private var serviceTarget: String {
        "gui/\(uid)/\(Self.label)"
    }

    /// The plist's XML. The state and hosts paths are passed through only when
    /// they were configured, so the helper inherits the user's defaults
    /// otherwise.
    public var plistContents: String {
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
            "<plist version=\"1.0\">",
            "<dict>",
            "    <key>Label</key>",
            "    <string>\(Self.label)</string>",
            "    <key>ProgramArguments</key>",
            "    <array>",
            "        <string>\(Self.escape(executablePath))</string>",
            "        <string>watch</string>",
            "    </array>",
            "    <key>RunAtLoad</key>",
            "    <true/>",
            "    <key>KeepAlive</key>",
            "    <true/>",
        ]
        var environment: [(String, String)] = []
        if let stateDirectory {
            environment.append(("DEADBOLT_STATE_DIR", stateDirectory.path))
        }
        if let hostsPath {
            environment.append(("DEADBOLT_HOSTS_PATH", hostsPath))
        }
        if !environment.isEmpty {
            lines.append("    <key>EnvironmentVariables</key>")
            lines.append("    <dict>")
            for (key, value) in environment {
                lines.append("        <key>\(Self.escape(key))</key>")
                lines.append("        <string>\(Self.escape(value))</string>")
            }
            lines.append("    </dict>")
        }
        lines.append("</dict>")
        lines.append("</plist>")
        return lines.joined(separator: "\n") + "\n"
    }

    public func install() throws {
        try FileManager.default.createDirectory(
            at: agentsDirectory,
            withIntermediateDirectories: true
        )
        try Data(plistContents.utf8).write(to: plistURL, options: .atomic)

        // Reinstalling replaces a loaded service; a missing one is fine.
        _ = try? runner.run(["bootout", serviceTarget])
        let result = try runner.run(["bootstrap", "gui/\(uid)", plistURL.path])
        guard result.status == 0 else {
            throw LaunchAgentError.launchctlFailed(
                command: ["bootstrap", "gui/\(uid)", plistURL.path],
                status: result.status,
                output: result.output
            )
        }
    }

    public func uninstall() throws {
        _ = try? runner.run(["bootout", serviceTarget])
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
        try FileManager.default.removeItem(at: plistURL)
    }

    public func status() -> LaunchAgentStatus {
        let installed = FileManager.default.fileExists(atPath: plistURL.path)
        guard installed else {
            return LaunchAgentStatus(installed: false, loaded: false)
        }
        let loaded = (try? runner.run(["print", serviceTarget]))?.status == 0
        return LaunchAgentStatus(installed: true, loaded: loaded)
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
