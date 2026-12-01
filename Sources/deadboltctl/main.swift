import Darwin
import DeadboltCore
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())

if arguments.contains("--version") || arguments.first == "version" {
    print("Deadbolt \(Deadbolt.version)")
    exit(0)
}

guard let command = arguments.first else {
    printUsage()
    exit(0)
}

switch command {
case "devices":
    runDevices(Array(arguments.dropFirst()))
case "identify":
    runIdentify(Array(arguments.dropFirst()))
case "enroll":
    runEnroll(Array(arguments.dropFirst()))
case "keys":
    runKeys(Array(arguments.dropFirst()))
case "unenroll":
    runUnenroll(Array(arguments.dropFirst()))
case "lock":
    runLock(Array(arguments.dropFirst()))
case "unlock":
    runUnlock(Array(arguments.dropFirst()))
case "status":
    runStatus(Array(arguments.dropFirst()))
case "reset":
    runReset(Array(arguments.dropFirst()))
case "block":
    runBlock(Array(arguments.dropFirst()))
case "enforce":
    runEnforce(Array(arguments.dropFirst()))
case "config":
    runConfig(Array(arguments.dropFirst()))
case "watch":
    runWatch(Array(arguments.dropFirst()))
case "agent":
    runAgent(Array(arguments.dropFirst()))
default:
    printUsage()
    exit(2)
}

func printUsage() {
    print("deadboltctl (Deadbolt \(Deadbolt.version))")
    print("usage: deadboltctl <command> [options]")
    print("  devices [--json] [--fake <fixture.json>]")
    print("  identify <selector> [--fake <fixture.json>]")
    print("  enroll <selector> [--label NAME] [--allow-weak] [--allow-internal] [--fake <fixture.json>]")
    print("  keys [--json]")
    print("  unenroll <selector-or-label>")
    print("  lock [--for <minutes>] [--app <bundle-id>]...")
    print("  unlock [--fake <fixture.json>]")
    print("  status [--json] [--fake <fixture.json>]")
    print("  config get <key>")
    print("  config set <key> <value>")
    print("  config list [--json]")
    print("  watch [--interval <seconds>] [--hosts-path <path>] [--once]")
    print("  agent install|uninstall|status [--json]")
    print("  reset --force")
    print("  block add-domain <domain>")
    print("  block remove-domain <domain>")
    print("  block add-app <bundle-id>")
    print("  block remove-app <bundle-id>")
    print("  block list [--json]")
    print("  enforce [--dry-run] [--hosts-path <path>]")
    print("environment: DEADBOLT_FAKE_DEVICES=<fixture.json>, DEADBOLT_STATE_DIR=<dir>,")
    print("             DEADBOLT_HOSTS_PATH=<hosts-path>, DEADBOLT_FAKE_APPS=<fixture.json>,")
    print("             DEADBOLT_NOW=<RFC3339>, DEADBOLT_LAUNCH_AGENTS_DIR=<dir>,")
    print("             DEADBOLT_LAUNCHCTL=<launchctl-path>")
}

func resolveSource(arguments: [String]) throws -> DeviceSource {
    if let index = arguments.firstIndex(of: "--fake") {
        let path: String
        if index + 1 < arguments.count {
            path = arguments[index + 1]
        } else {
            throw CLIError.missingFakePath
        }
        return try FixtureDeviceSource(contentsOf: URL(fileURLWithPath: path))
    }

    if let envPath = ProcessInfo.processInfo.environment["DEADBOLT_FAKE_DEVICES"],
       !envPath.isEmpty {
        return try FixtureDeviceSource(contentsOf: URL(fileURLWithPath: envPath))
    }

    return SystemDeviceSource()
}

func runDevices(_ arguments: [String]) {
    let json = arguments.contains("--json")
    do {
        let source = try resolveSource(arguments: arguments)
        let devices = try source.listDevices()
        if json {
            let records = devices.map(DeviceRecord.init(identity:))
            let data = try DeadboltJSON.encoder.encode(records)
            print(String(data: data, encoding: .utf8) ?? "")
        } else {
            for (index, device) in devices.enumerated() {
                let assessment = device.assessment
                let refused = assessment.refused ? " [refused]" : ""
                print("\(index + 1)\t\(assessment.tier.rawValue)\t\(device.displayName)\t\(assessment.reason)\(refused)")
            }
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runIdentify(_ arguments: [String]) {
    guard let selectorValue = extractSelector(arguments) else {
        fputs("error: identify requires a selector\n", stderr)
        exit(2)
    }

    do {
        let source = try resolveSource(arguments: arguments)
        let devices = try source.listDevices()
        guard let device = selectDevice(selectorValue, from: devices) else {
            fputs("error: no device matches selector '\(selectorValue)'\n", stderr)
            exit(1)
        }
        let assessment = device.assessment
        print("name: \(device.displayName)")
        print("tier: \(assessment.tier.rawValue)")
        print("reason: \(assessment.reason)")
        if assessment.refused {
            print("refused: true")
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runEnroll(_ arguments: [String]) {
    guard let selectorValue = extractSelector(arguments) else {
        fputs("error: enroll requires a selector\n", stderr)
        exit(2)
    }

    let allowWeak = arguments.contains("--allow-weak")
    let allowInternal = arguments.contains("--allow-internal")

    do {
        let source = try resolveSource(arguments: arguments)
        let devices = try source.listDevices()
        guard let device = selectDevice(selectorValue, from: devices) else {
            fputs("error: no device matches selector '\(selectorValue)'\n", stderr)
            exit(1)
        }
        try EnrollmentPolicy.validate(device, allowWeak: allowWeak, allowInternal: allowInternal)
        try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "enroll")

        let label = value(for: "--label", in: arguments) ?? device.displayName
        let assessment = device.assessment
        if assessment.tier == .D && allowWeak {
            fputs(
                "warning: enrolling a weak (tier D) key via --allow-weak opt-in; this identity is not unique and can be spoofed\n",
                stderr
            )
        }
        let record = KeyRecord(
            fingerprint: device.fingerprint,
            tier: assessment.tier,
            label: label,
            createdAt: Date()
        )
        try KeyRegistry(directory: StateDirectory.resolve()).enroll(record)
        print("enrolled \(record.label) (tier \(record.tier.rawValue)) \(record.fingerprint)")
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runKeys(_ arguments: [String]) {
    let json = arguments.contains("--json")
    do {
        let keys = try KeyRegistry(directory: StateDirectory.resolve()).load()
        if json {
            let data = try DeadboltJSON.encoder.encode(keys)
            print(String(data: data, encoding: .utf8) ?? "")
        } else {
            if keys.isEmpty {
                print("no keys enrolled")
            } else {
                let formatter = ISO8601DateFormatter()
                for (index, key) in keys.enumerated() {
                    print("\(index + 1)\t\(key.tier.rawValue)\t\(key.label)\t\(key.fingerprint)\t\(formatter.string(from: key.createdAt))")
                }
            }
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runUnenroll(_ arguments: [String]) {
    guard let selectorValue = extractSelector(arguments) else {
        fputs("error: unenroll requires a selector or label\n", stderr)
        exit(2)
    }
    do {
        try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "unenroll")
        let removed = try KeyRegistry(directory: StateDirectory.resolve()).unenroll(selectorValue)
        if removed == 0 {
            fputs("error: no enrolled key matches '\(selectorValue)'\n", stderr)
            exit(1)
        }
        print("unenrolled \(removed) key(s)")
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runLock(_ arguments: [String]) {
    do {
        let now = Clock.now()
        let lockedUntil: Date?
        if let minutesValue = value(for: "--for", in: arguments) {
            guard let minutes = Int(minutesValue), minutes > 0 else {
                fputs("error: --for requires a positive integer number of minutes\n", stderr)
                exit(2)
            }
            lockedUntil = now.addingTimeInterval(TimeInterval(minutes * 60))
        } else {
            lockedUntil = nil
        }
        let apps = LockSession.normalizeApps(values(for: "--app", in: arguments))
        try LockStore(directory: StateDirectory.resolve())
            .write(.locked, lockedUntil: lockedUntil, apps: apps)
        print("locked")
        if let lockedUntil {
            print("lockedUntil: \(Clock.formatRFC3339(lockedUntil))")
        }
        if !apps.isEmpty {
            print("apps: \(apps.joined(separator: ","))")
        }
        enforceAfterLockChange(
            arguments: arguments,
            snapshot: LockSnapshot(state: .locked, lockedUntil: lockedUntil, apps: apps),
            now: now
        )
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runUnlock(_ arguments: [String]) {
    do {
        let store = LockStore(directory: StateDirectory.resolve())
        let snapshot = try store.readSnapshot()
        let now = Clock.now()

        // An elapsed timed session is already over: nothing to unlock.
        if LockSession.effectiveState(snapshot, now: now) == .unlocked {
            try store.write(.unlocked)
            print("unlocked")
            enforceAfterLockChange(
                arguments: arguments,
                snapshot: LockSnapshot(state: .unlocked),
                now: now
            )
            return
        }

        if let remaining = LockMachine.remainingMinutes(lockedUntil: snapshot.lockedUntil, now: now) {
            fputs("error: timed lock active, \(remaining) minute(s) remaining\n", stderr)
            exit(1)
        }

        let source = try resolveSource(arguments: arguments)
        let devices = try source.listDevices()
        let keys = try KeyRegistry(directory: StateDirectory.resolve()).load()
        guard LockMachine.canUnlock(devices: devices, keys: keys) else {
            fputs("error: no enrolled key attached\n", stderr)
            exit(1)
        }
        try store.write(.unlocked)
        print("unlocked")
        enforceAfterLockChange(
            arguments: arguments,
            snapshot: LockSnapshot(state: .unlocked),
            now: now
        )
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

/// After a lock/unlock, applies or clears enforcement when a hosts path is
/// configured, or when the lock was started for specific apps. Never fails the
/// command: a non-writable hosts file is reported and the command continues.
func enforceAfterLockChange(arguments: [String], snapshot: LockSnapshot, now: Date) {
    let hostsPath = configuredHostsPath(arguments: arguments)
    guard hostsPath != nil || !snapshot.apps.isEmpty else { return }
    do {
        let blockList = try BlockStore(directory: StateDirectory.resolve()).load()
        let terminator = try resolveTerminator()
        let report = try Enforcer.run(
            snapshot: snapshot,
            blockList: blockList,
            hostsBlocker: hostsPath.map { HostsBlocker(hostsPath: $0) },
            terminator: terminator,
            dryRun: false,
            now: now
        )
        printEnforcement(report)
    } catch {
        fputs("warning: enforcement skipped: \(error)\n", stderr)
    }
}

func runStatus(_ arguments: [String]) {
    let json = arguments.contains("--json")
    do {
        let store = LockStore(directory: StateDirectory.resolve())
        let snapshot = try store.readSnapshot()
        let now = Clock.now()
        let state = LockSession.effectiveState(snapshot, now: now)
        let activeUntil = state == .locked ? snapshot.lockedUntil : nil
        let sessionApps = state == .locked ? snapshot.apps : []
        let keys = try KeyRegistry(directory: StateDirectory.resolve()).load()
        let source = try resolveSource(arguments: arguments)
        let devices = try source.listDevices()
        let attached = LockMachine.attachedKey(devices: devices, keys: keys)
        let remaining = LockMachine.remainingMinutes(lockedUntil: activeUntil, now: now)

        if json {
            let report = StatusReport(
                state: state.rawValue,
                attachedKey: attached?.label,
                lockedUntil: activeUntil,
                remainingMinutes: remaining,
                sessionApps: sessionApps
            )
            let data = try DeadboltJSON.encoder.encode(report)
            print(String(data: data, encoding: .utf8) ?? "")
        } else {
            print("state: \(state.rawValue)")
            if let activeUntil {
                print("lockedUntil: \(Clock.formatRFC3339(activeUntil))")
                if let remaining {
                    print("remainingMinutes: \(remaining)")
                }
            }
            if !sessionApps.isEmpty {
                print("sessionApps: \(sessionApps.joined(separator: ","))")
            }
            print("attachedKey: \(attached?.label ?? "none")")
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runReset(_ arguments: [String]) {
    guard arguments.contains("--force") else {
        fputs("error: reset requires --force\n", stderr)
        exit(2)
    }
    do {
        try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "reset")
        try KeyRegistry(directory: StateDirectory.resolve()).removeAll()
        try LockStore(directory: StateDirectory.resolve()).remove()
        print("reset complete")
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

private struct StatusReport: Encodable {
    let state: String
    let attachedKey: String?
    let lockedUntil: Date?
    let remainingMinutes: Int?
    let sessionApps: [String]
}

func runBlock(_ arguments: [String]) {
    guard let sub = arguments.first else {
        fputs("error: block requires a subcommand\n", stderr)
        exit(2)
    }
    do {
        let store = BlockStore(directory: StateDirectory.resolve())
        switch sub {
        case "add-domain":
            guard let domain = arguments.dropFirst().first else {
                fputs("error: add-domain requires a domain\n", stderr)
                exit(2)
            }
            try store.addDomain(domain)
            print("added domain \(domain)")
        case "remove-domain":
            guard let domain = arguments.dropFirst().first else {
                fputs("error: remove-domain requires a domain\n", stderr)
                exit(2)
            }
            try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "block remove-domain")
            try store.removeDomain(domain)
            print("removed domain \(domain)")
        case "add-app":
            guard let bundleID = arguments.dropFirst().first else {
                fputs("error: add-app requires a bundle identifier\n", stderr)
                exit(2)
            }
            try store.addApp(bundleID)
            print("added app \(bundleID)")
        case "remove-app":
            guard let bundleID = arguments.dropFirst().first else {
                fputs("error: remove-app requires a bundle identifier\n", stderr)
                exit(2)
            }
            try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "block remove-app")
            try store.removeApp(bundleID)
            print("removed app \(bundleID)")
        case "list":
            let list = try store.load()
            if arguments.contains("--json") {
                printBlockListJSON(list)
            } else {
                printBlockListHuman(list)
            }
        default:
            fputs("error: unknown block subcommand '\(sub)'\n", stderr)
            exit(2)
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runEnforce(_ arguments: [String]) {
    let dryRun = arguments.contains("--dry-run")
    let hostsPath = HostsPath.resolve(
        explicit: value(for: "--hosts-path", in: arguments),
        environment: ProcessInfo.processInfo.environment
    )
    do {
        let stateDir = StateDirectory.resolve()
        let snapshot = try LockStore(directory: stateDir).readSnapshot()
        let blockList = try BlockStore(directory: stateDir).load()
        let terminator = try resolveTerminator()
        let report = try Enforcer.run(
            snapshot: snapshot,
            blockList: blockList,
            hostsBlocker: HostsBlocker(hostsPath: hostsPath),
            terminator: terminator,
            dryRun: dryRun,
            now: Clock.now()
        )
        printEnforcement(report)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

func runConfig(_ arguments: [String]) {
    guard let sub = arguments.first else {
        fputs("error: config requires a subcommand (get/set/list)\n", stderr)
        exit(2)
    }
    do {
        let store = ConfigStore(directory: StateDirectory.resolve())
        switch sub {
        case "get":
            guard let key = arguments.dropFirst().first else {
                fputs("error: config get requires a key\n", stderr)
                exit(2)
            }
            guard key == "lockOnKeyRemoval" else {
                fputs("error: unknown config key '\(key)'\n", stderr)
                exit(2)
            }
            let value = try store.lockOnKeyRemoval()
            print(value ? "on" : "off")
        case "set":
            guard let key = arguments.dropFirst().first else {
                fputs("error: config set requires a key\n", stderr)
                exit(2)
            }
            guard let value = arguments.dropFirst().dropFirst().first else {
                fputs("error: config set requires a value\n", stderr)
                exit(2)
            }
            guard key == "lockOnKeyRemoval" else {
                fputs("error: unknown config key '\(key)'\n", stderr)
                exit(2)
            }
            switch value {
            case "on":
                try store.setLockOnKeyRemoval(true)
            case "off":
                try store.setLockOnKeyRemoval(false)
            default:
                fputs("error: lockOnKeyRemoval must be 'on' or 'off'\n", stderr)
                exit(2)
            }
            print("lockOnKeyRemoval \(value)")
        case "list":
            let value = try store.lockOnKeyRemoval()
            if arguments.contains("--json") {
                let data = try DeadboltJSON.encoder.encode(ConfigList(lockOnKeyRemoval: value))
                print(String(data: data, encoding: .utf8) ?? "")
            } else {
                print("lockOnKeyRemoval\t\(value ? "on" : "off")")
            }
        default:
            fputs("error: unknown config subcommand '\(sub)'\n", stderr)
            exit(2)
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

private struct ConfigList: Encodable {
    let lockOnKeyRemoval: Bool
}

private struct AgentStatusReport: Encodable {
    let installed: Bool
    let loaded: Bool
    let state: String
}

func runAgent(_ arguments: [String]) {
    guard let sub = arguments.first else {
        fputs("error: agent requires a subcommand (install/uninstall/status)\n", stderr)
        exit(2)
    }
    let json = arguments.contains("--json")
    let manager = resolveLaunchAgentManager()
    do {
        switch sub {
        case "install":
            try manager.install()
            if json {
                try printAgentStatus(manager.status())
            } else {
                print("installed \(LaunchAgentManager.label)")
                print("plist: \(manager.plistURL.path)")
            }
        case "uninstall":
            // Removing the helper during a lock would end enforcement without the key.
            try LockGuard.requireUnlocked(LockStore(directory: StateDirectory.resolve()), for: "agent uninstall")
            try manager.uninstall()
            if json {
                try printAgentStatus(manager.status())
            } else {
                print("uninstalled \(LaunchAgentManager.label)")
            }
        case "status":
            let status = manager.status()
            if json {
                try printAgentStatus(status)
            } else {
                print("installed: \(status.installed ? "yes" : "no")")
                print("loaded: \(status.loaded ? "yes" : "no")")
                print("state: \(status.state)")
            }
        default:
            fputs("error: unknown agent subcommand '\(sub)'\n", stderr)
            exit(2)
        }
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

private func printAgentStatus(_ status: LaunchAgentStatus) throws {
    let report = AgentStatusReport(
        installed: status.installed,
        loaded: status.loaded,
        state: status.state
    )
    let data = try DeadboltJSON.encoder.encode(report)
    print(String(data: data, encoding: .utf8) ?? "")
}

func resolveLaunchAgentManager() -> LaunchAgentManager {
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
        executablePath: absoluteExecutablePath(),
        stateDirectory: stateDirectory,
        hostsPath: hostsPath,
        runner: runner
    )
}

func absoluteExecutablePath() -> String {
    if let path = Bundle.main.executablePath, !path.isEmpty {
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
    let argument = CommandLine.arguments.first ?? "deadboltctl"
    let url: URL
    if argument.hasPrefix("/") {
        url = URL(fileURLWithPath: argument)
    } else {
        url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(argument)
    }
    return url.standardizedFileURL.resolvingSymlinksInPath().path
}

private func handleSIGINT(_ signal: Int32) {
    exit(0)
}

func runWatch(_ arguments: [String]) {
    let once = arguments.contains("--once")
    let interval = Int(value(for: "--interval", in: arguments) ?? "") ?? 2
    let hostsPath = configuredHostsPath(arguments: arguments)
        ?? HostsPath.resolve(explicit: nil, environment: ProcessInfo.processInfo.environment)

    let engine: WatchEngine
    do {
        engine = WatchEngine(
            stateDirectory: StateDirectory.resolve(),
            hostsPath: hostsPath,
            deviceSource: try resolveSource(arguments: arguments),
            terminator: try resolveTerminator()
        )
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }

    if once {
        do {
            let outcome = try engine.tick()
            print("state: \(outcome.state.rawValue)")
            print("hosts: \(outcome.hostsAction == .applied ? "applied" : "cleared")")
            exit(0)
        } catch {
            fputs("error: \(error)\n", stderr)
            exit(1)
        }
    }

    signal(SIGINT, handleSIGINT)
    var lastState: LockState?
    var lastHostsAction: EnforcementResult.HostsAction?
    while true {
        do {
            let outcome = try engine.tick()
            if lastState != outcome.state {
                print("state: \(outcome.state.rawValue)")
                lastState = outcome.state
            }
            if lastHostsAction != outcome.hostsAction {
                print("hosts: \(outcome.hostsAction == .applied ? "applied" : "cleared")")
                lastHostsAction = outcome.hostsAction
            }
        } catch {
            fputs("error: \(error)\n", stderr)
        }
        Thread.sleep(forTimeInterval: TimeInterval(max(1, interval)))
    }
}

func configuredHostsPath(arguments: [String]) -> String? {
    if let explicit = value(for: "--hosts-path", in: arguments), !explicit.isEmpty {
        return explicit
    }
    if let env = ProcessInfo.processInfo.environment["DEADBOLT_HOSTS_PATH"], !env.isEmpty {
        return env
    }
    return nil
}

func resolveTerminator() throws -> AppTerminator {
    if let env = ProcessInfo.processInfo.environment["DEADBOLT_FAKE_APPS"], !env.isEmpty {
        return try FakeAppTerminator(contentsOf: URL(fileURLWithPath: env))
    }
    return SystemAppTerminator()
}

func printBlockListJSON(_ list: BlockList) {
    let values = list.domains + list.apps
    let data = try! DeadboltJSON.encoder.encode(values)
    print(String(data: data, encoding: .utf8) ?? "")
}

func printBlockListHuman(_ list: BlockList) {
    if list.domains.isEmpty && list.apps.isEmpty {
        print("no blocked domains or apps")
        return
    }
    for domain in list.domains {
        print("domain\t\(domain)")
    }
    for app in list.apps {
        print("app\t\(app)")
    }
}

func printEnforcement(_ report: EnforcementResult) {
    let action: String
    switch (report.hostsAction, report.dryRun) {
    case (.applied, true): action = "would-apply"
    case (.cleared, true): action = "would-clear"
    case (.applied, false): action = "applied"
    case (.cleared, false): action = "cleared"
    case (.skipped, _): action = "skipped"
    }
    print("hosts: \(action)")
    guard report.hostsAction != .cleared else { return }
    if report.dryRun {
        print("apps would terminate: \(report.appsTerminated)")
    } else {
        print("apps terminated: \(report.appsTerminated)")
    }
    if report.hostsAction == .applied {
        print("domains: \(report.domains)")
    }
}

func extractSelector(_ arguments: [String]) -> String? {
    let valueFlags: Set<String> = ["--fake", "--label"]
    var skipNext = false
    for argument in arguments {
        if valueFlags.contains(argument) {
            skipNext = true
            continue
        }
        if skipNext {
            skipNext = false
            continue
        }
        if argument.hasPrefix("--") { continue }
        return argument
    }
    return nil
}

func value(for flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
        return nil
    }
    return arguments[index + 1]
}

/// Every value supplied for a repeatable flag, in order.
func values(for flag: String, in arguments: [String]) -> [String] {
    var result: [String] = []
    for (index, argument) in arguments.enumerated() where argument == flag {
        if index + 1 < arguments.count {
            result.append(arguments[index + 1])
        }
    }
    return result
}

func selectDevice(_ selector: String, from devices: [USBDeviceIdentity]) -> USBDeviceIdentity? {
    if let index = Int(selector), (1...devices.count).contains(index) {
        return devices[index - 1]
    }

    let needle = selector.lowercased()
    let exact = devices.filter { device in
        candidateFields(device).contains { $0.lowercased() == needle }
    }
    if exact.count == 1 { return exact[0] }
    if exact.count > 1 { return nil }

    let substring = devices.filter { device in
        candidateFields(device).contains { $0.lowercased().contains(needle) }
    }
    return substring.count == 1 ? substring[0] : nil
}

func candidateFields(_ device: USBDeviceIdentity) -> [String] {
    [
        device.name,
        device.serialNumber,
        device.volumeUUID,
        device.containerID,
        device.vendorName,
        device.productName,
    ].compactMap { $0 }
}

enum CLIError: Error, CustomStringConvertible {
    case missingFakePath

    var description: String {
        switch self {
        case .missingFakePath:
            return "--fake requires a fixture path"
        }
    }
}
