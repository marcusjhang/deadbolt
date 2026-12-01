import AppKit
import DeadboltCore
import SwiftUI

@main
struct DeadboltApp: App {
    @StateObject private var viewModel: DeadboltViewModel

    init() {
        let arguments = Array(CommandLine.arguments.dropFirst())

        if arguments.contains("--version") {
            print("Deadbolt \(Deadbolt.version)")
            exit(0)
        }

        if arguments.contains("--diagnostics") {
            let report = Diagnostics.report(
                stateDirectory: StateDirectory.resolve(),
                hostsPath: HostsPath.resolve(
                    explicit: nil,
                    environment: ProcessInfo.processInfo.environment
                ),
                deviceSource: AppEnvironment.resolveDeviceSource()
            )
            do {
                let data = try DeadboltJSON.encoder.encode(report)
                print(String(data: data, encoding: .utf8) ?? "")
                exit(0)
            } catch {
                fputs("error: \(error)\n", stderr)
                exit(1)
            }
        }

        _viewModel = StateObject(
            wrappedValue: DeadboltViewModel(controller: AppEnvironment.makeController())
        )
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarMenu(viewModel: viewModel)
        } label: {
            Image(systemName: viewModel.snapshot.symbolName)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class DeadboltViewModel: ObservableObject {
    @Published var snapshot: MenuBarModel
    @Published var selectedApps: Set<String> = []
    @Published var durationMinutes = 25
    private let controller: DeadboltController
    private var refreshTask: Task<Void, Never>?

    init(controller: DeadboltController) {
        self.controller = controller
        self.snapshot = controller.menuBarModel()
        self.refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        snapshot = controller.refresh()
        // Keep only selections that are still running and offered.
        let offered = Set(snapshot.availableApps.map(\.bundleIdentifier))
        selectedApps.formIntersection(offered)
    }

    func setSelected(_ app: RunningApp, isSelected: Bool) {
        if isSelected {
            selectedApps.insert(app.bundleIdentifier)
        } else {
            selectedApps.remove(app.bundleIdentifier)
        }
    }

    func startSession() {
        controller.startTimedSession(minutes: durationMinutes, apps: Array(selectedApps))
        selectedApps.removeAll()
        refresh()
    }

    func lock() {
        controller.lock()
        refresh()
    }

    func unlock() {
        controller.unlock()
        refresh()
    }
}

struct MenuBarMenu: View {
    @ObservedObject var viewModel: DeadboltViewModel

    var body: some View {
        let model = viewModel.snapshot
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: model.symbolName)
                Text("Deadbolt")
                    .font(.headline)
                Spacer()
                Text(model.statusText)
                    .foregroundStyle(.secondary)
            }
            Text("Key: \(model.attachedKeyDescription)")
                .font(.callout)
            Text("Helper: \(model.helperText)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let remaining = model.remainingTimeString {
                Text(remaining)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !model.sessionApps.isEmpty {
                Text("Blocking: \(model.sessionApps.map(displayName(forBundleID:)).joined(separator: ", "))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Divider()

            if model.state == .locked {
                Text("Blocked apps are terminated again if they relaunch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Apps to block")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.availableApps.isEmpty {
                    Text("No running apps")
                        .font(.caption)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(model.availableApps, id: \.bundleIdentifier) { app in
                                Toggle(isOn: Binding(
                                    get: { viewModel.selectedApps.contains(app.bundleIdentifier) },
                                    set: { viewModel.setSelected(app, isSelected: $0) }
                                )) {
                                    Text(app.name)
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                    }
                    // A ScrollView in a menu-bar window collapses to one row
                    // unless it gets an explicit height.
                    .frame(height: min(CGFloat(model.availableApps.count) * 22, 160))
                }
                Stepper(
                    "Lock for \(viewModel.durationMinutes) min",
                    value: $viewModel.durationMinutes,
                    in: 5...240,
                    step: 5
                )
                Button("Start Timed Lock") {
                    viewModel.startSession()
                }
                .disabled(viewModel.selectedApps.isEmpty)
            }

            Divider()

            HStack {
                Button("Lock") { viewModel.lock() }
                    .disabled(model.state == .locked)
                Button("Unlock") { viewModel.unlock() }
                    .disabled(!model.unlockEnabled)
            }

            Divider()

            if model.enrolledKeys.isEmpty {
                Text("No keys enrolled")
            } else {
                ForEach(model.enrolledKeys, id: \.fingerprint) { key in
                    Text("\(key.label) (\(key.tier.rawValue))")
                }
            }

            Divider()

            Button("Quit Deadbolt") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding()
        .frame(width: 320)
    }
}

/// The app's display name for a bundle identifier, falling back to the identifier.
@MainActor
func displayName(forBundleID bundleID: String) -> String {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
        return bundleID
    }
    return FileManager.default.displayName(atPath: url.path)
        .replacingOccurrences(of: ".app", with: "")
}
