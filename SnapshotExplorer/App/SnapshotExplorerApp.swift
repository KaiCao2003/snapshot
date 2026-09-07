import AppKit
import SwiftUI

@main
struct SnapshotExplorerApp: App {
    @NSApplicationDelegateAdaptor(SnapshotExplorerAppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        let runner: any SMBCommandRunning
        #if DEBUG
        runner = ProcessInfo.processInfo.arguments.contains("--ui-testing")
            ? UITestSMBCommandRunner() : POSIXCommandRunner()
        #else
        runner = POSIXCommandRunner()
        #endif
        let model = AppModel(
            resolver: LiveSMBMountResolver(commandRunner: runner),
            catalog: SnapshotCatalog(commandRunner: runner),
            mountManager: SnapshotMountManager(commandRunner: runner),
            recoveryEngine: RecoveryEngine()
        )
        _model = StateObject(wrappedValue: model)
    }

    var body: some Scene {
        WindowGroup("Snapshot Explorer", id: "browser") {
            SnapshotExplorerRootView(model: model)
                .task { await model.start() }
                .onAppear {
                    appDelegate.shutdownAction = { [weak model] in
                        guard let model else { return }
                        await model.shutdown()
                    }
                    appDelegate.toggleHiddenFilesAction = { [weak model] in
                        guard model?.currentShare != nil else { return }
                        model?.toggleHiddenFiles()
                    }
                }
        }
        .defaultSize(width: 1_280, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            SnapshotExplorerCommands(model: model)
        }

        Settings {
            SnapshotExplorerSettingsView()
        }
    }
}

@MainActor
final class SnapshotExplorerAppDelegate: NSObject, NSApplicationDelegate {
    var shutdownAction: (@MainActor @Sendable () async -> Void)?
    var toggleHiddenFilesAction: (@MainActor @Sendable () -> Void)?
    private var keyEventMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard modifiers == [.command, .shift],
                  event.keyCode == 47 else { return event }
            self?.toggleHiddenFilesAction?()
            return nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
            self.keyEventMonitor = nil
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdownAction else { return .terminateNow }
        Task { @MainActor in
            await shutdownAction()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct SnapshotExplorerSettingsView: View {
    var body: some View {
        Form {
            Section("Snapshot Mounts") {
                LabeledContent("Cache limit", value: "3 versions")
                LabeledContent("Idle lifetime", value: "90 seconds")
                Text("Historical volumes are mounted read only and normally ejected when no browser, Finder window, or recovery operation is using them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Authentication") {
                Text("Snapshot Explorer uses SMB sessions already connected in Finder. It never requests or stores your share password.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 250)
        .navigationTitle("Snapshot Explorer Settings")
    }
}
