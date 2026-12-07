import AppKit
import SwiftUI

struct SnapshotExplorerRootView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.currentShare == nil {
                SnapshotShareLibraryView(model: model)
                    .transition(.opacity)
            } else {
                SnapshotBrowserView(model: model, onRequestExit: model.leaveTimeMachine)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 900, minHeight: 600)
        .background {
            ZStack {
                WindowSceneConfigurator()

                HiddenFilesShortcutMonitor {
                    guard model.currentShare != nil else { return }
                    model.toggleHiddenFiles()
                }
            }
            .frame(width: 0, height: 0)
        }
        .sheet(item: $model.recoveryReview, onDismiss: model.recoveryReviewDidDismiss) { review in
            RecoveryConflictSheet(model: model, initialReview: review)
                .interactiveDismissDisabled(model.recoveryActivity.isBusy)
        }
        .alert(item: $model.presentedIssue) { issue in
            Alert(
                title: Text(issue.title),
                message: Text([issue.message, issue.recoverySuggestion]
                    .compactMap { $0 }
                    .joined(separator: "\n\n")),
                dismissButton: .default(Text("OK"))
            )
        }
        .onExitCommand {
            if model.isChangingVersion {
                model.cancelVersionChange()
            } else if model.currentShare != nil {
                model.leaveTimeMachine()
            } else if let window = NSApp.keyWindow, window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.36, dampingFraction: 1),
            value: model.currentShare?.id
        )
    }
}

private struct SnapshotShareLibraryView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(nsColor: .windowBackgroundColor),
                    Color(nsColor: .underPageBackgroundColor)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(spacing: 24) {
                Image(systemName: "clock.arrow.2.circlepath")
                    .font(.system(size: 52, weight: .light))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)

                VStack(spacing: 7) {
                    Text("Snapshot Explorer")
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                    Text("Choose a mounted SMB share to enter its history.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if model.shares.isEmpty {
                    Button("Choose SMB Share…", action: model.chooseMountedShare)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityLabel("Choose SMB Share")
                } else {
                    VStack(spacing: 10) {
                        ForEach(model.shares) { share in
                            Button {
                                model.selectShare(share.id)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "externaldrive.connected.to.line.below")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(share.name)
                                            .font(.headline)
                                        Text(share.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16)
                                .frame(height: 58)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(.separator.opacity(0.7))
                            }
                        }

                        Button("Choose Another SMB Share…", action: model.chooseMountedShare)
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: 500)
                }
            }
            .padding(44)
        }
    }
}

private struct WindowSceneConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> BrowserWindowProbe { BrowserWindowProbe() }
    func updateNSView(_ view: BrowserWindowProbe, context: Context) {}
}

private final class BrowserWindowProbe: NSView {
    private weak var configuredWindow: NSWindow?
    private var requestedInitialFullScreen = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, configuredWindow !== window else { return }
        NotificationCenter.default.removeObserver(self)
        configuredWindow = window
        requestedInitialFullScreen = false

        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isMovableByWindowBackground = true
        hideWindowButtons()

        let notifications = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            notifications.addObserver(self, selector: #selector(scheduleInitialFullScreen), name: name, object: window)
        }
        for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
            notifications.addObserver(self, selector: #selector(hideWindowButtons), name: name, object: window)
        }
        scheduleInitialFullScreen()
    }

    @objc private func hideWindowButtons() {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            configuredWindow?.standardWindowButton(type)?.isHidden = true
        }
    }

    @objc private func scheduleInitialFullScreen() {
        guard !requestedInitialFullScreen else { return }
        // AppKit must finish ordering the window before it can move it to a Space.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = configuredWindow, window.isVisible,
                  !requestedInitialFullScreen else { return }
            requestedInitialFullScreen = true
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--ui-testing") { return }
            #endif
            if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
        }
    }
}

private struct HiddenFilesShortcutMonitor: NSViewRepresentable {
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> NSView {
        context.coordinator.action = action
        context.coordinator.start()
        return NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor
    final class Coordinator {
        var action: @MainActor () -> Void = {}
        private var monitor: Any?

        func start() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                guard modifiers == [.command, .shift],
                      event.keyCode == 47 else { return event }
                self?.action()
                return nil
            }
        }

        func stop() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }

    }
}

#Preview {
    Text("Snapshot Explorer")
        .frame(width: 1_100, height: 700)
}
