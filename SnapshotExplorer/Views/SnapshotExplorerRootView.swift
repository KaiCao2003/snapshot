import AppKit
import SwiftUI

struct SnapshotExplorerRootView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wantsNativeFullScreen = false
    @State private var fullScreenPhase: NativeFullScreenPhase = .windowed
    @State private var leaveAfterFullScreenExit = false

    var body: some View {
        Group {
            if model.currentShare == nil {
                SnapshotShareLibraryView(model: model)
                    .transition(.opacity)
            } else {
                SnapshotBrowserView(model: model, onRequestExit: requestLeaveTimeMachine)
                    .transition(.opacity)
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .background {
            ZStack {
                WindowSceneConfigurator(
                    isImmersive: wantsNativeFullScreen,
                    onPhaseChange: receiveFullScreenPhase,
                    onUserExitedFullScreen: userExitedNativeFullScreen
                )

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
            requestLeaveTimeMachine()
        }
        .onChange(of: model.currentShare?.id, initial: true) { _, shareID in
            if shareID != nil {
                leaveAfterFullScreenExit = false
                #if DEBUG
                wantsNativeFullScreen = !ProcessInfo.processInfo.arguments.contains("--ui-testing")
                #else
                wantsNativeFullScreen = true
                #endif
            } else {
                wantsNativeFullScreen = false
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.36, dampingFraction: 1),
            value: model.currentShare?.id
        )
    }

    private func requestLeaveTimeMachine() {
        guard model.currentShare != nil, !model.recoveryActivity.isBusy else { return }
        guard fullScreenPhase != .windowed else {
            model.leaveTimeMachine()
            return
        }
        leaveAfterFullScreenExit = true
        wantsNativeFullScreen = false
    }

    private func receiveFullScreenPhase(_ phase: NativeFullScreenPhase) {
        fullScreenPhase = phase
        guard phase == .windowed, leaveAfterFullScreenExit else { return }
        leaveAfterFullScreenExit = false
        model.leaveTimeMachine()
    }

    private func userExitedNativeFullScreen() {
        wantsNativeFullScreen = false
        leaveAfterFullScreenExit = false
        guard model.currentShare != nil, !model.recoveryActivity.isBusy else { return }
        model.leaveTimeMachine()
    }
}

private enum NativeFullScreenPhase: Equatable, Sendable {
    case windowed
    case entering
    case fullScreen
    case exiting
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
    let isImmersive: Bool
    let onPhaseChange: (NativeFullScreenPhase) -> Void
    let onUserExitedFullScreen: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowProbeView(frame: .zero)
        view.windowDidChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        context.coordinator.update(
            isImmersive: isImmersive,
            onPhaseChange: onPhaseChange,
            onUserExitedFullScreen: onUserExitedFullScreen
        )
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.update(
            isImmersive: isImmersive,
            onPhaseChange: onPhaseChange,
            onUserExitedFullScreen: onUserExitedFullScreen
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        private enum TransitionOrigin {
            case request(Int)
            case external
        }

        private struct Transition {
            let target: Bool
            let origin: TransitionOrigin
        }

        private weak var window: NSWindow?
        private var desiredImmersive = false
        private var receivedInitialRequest = false
        private var requestRevision = 0
        private var attemptedRevision: Int?
        private var transition: Transition?
        private var lastReportedPhase: NativeFullScreenPhase?
        private var updateScheduled = false
        private var onPhaseChange: (NativeFullScreenPhase) -> Void = { _ in }
        private var onUserExitedFullScreen: () -> Void = {}

        func update(
            isImmersive: Bool,
            onPhaseChange: @escaping (NativeFullScreenPhase) -> Void,
            onUserExitedFullScreen: @escaping () -> Void
        ) {
            if !receivedInitialRequest || desiredImmersive != isImmersive {
                receivedInitialRequest = true
                desiredImmersive = isImmersive
                requestRevision += 1
                attemptedRevision = nil
            }
            self.onPhaseChange = onPhaseChange
            self.onUserExitedFullScreen = onUserExitedFullScreen
            scheduleWindowUpdate()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            window = nil
            transition = nil
        }

        func attach(to window: NSWindow?) {
            guard let window else { return }
            guard self.window !== window else { return }
            NotificationCenter.default.removeObserver(self)
            self.window = window

            NotificationCenter.default.addObserver(
                self,
                selector: #selector(willEnterFullScreen),
                name: NSWindow.willEnterFullScreenNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(didEnterFullScreen),
                name: NSWindow.didEnterFullScreenNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(willExitFullScreen),
                name: NSWindow.willExitFullScreenNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(didExitFullScreen),
                name: NSWindow.didExitFullScreenNotification,
                object: window
            )
            scheduleWindowUpdate()
        }

        private func scheduleWindowUpdate() {
            guard !updateScheduled else { return }
            updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                updateScheduled = false
                applyAppearance()
                reconcileFullScreen()
            }
        }

        private func applyAppearance() {
            guard let window else { return }
            window.title = "Snapshot Explorer"
            let isActuallyFullScreen = window.styleMask.contains(.fullScreen)
            let presentsImmersiveChrome = desiredImmersive || isActuallyFullScreen || transition != nil
            let titleVisibility: NSWindow.TitleVisibility = presentsImmersiveChrome ? .hidden : .visible
            if window.titleVisibility != titleVisibility { window.titleVisibility = titleVisibility }
            if window.titlebarAppearsTransparent != presentsImmersiveChrome {
                window.titlebarAppearsTransparent = presentsImmersiveChrome
            }
            let backgroundColor: NSColor = presentsImmersiveChrome ? .black : .windowBackgroundColor
            if window.backgroundColor != backgroundColor { window.backgroundColor = backgroundColor }
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            if presentsImmersiveChrome {
                if !window.styleMask.contains(.fullSizeContentView) {
                    window.styleMask.insert(.fullSizeContentView)
                }
            } else if window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.remove(.fullSizeContentView)
            }
            if !window.collectionBehavior.contains(.fullScreenPrimary) {
                window.collectionBehavior.insert(.fullScreenPrimary)
            }

            for buttonType in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                let button = window.standardWindowButton(buttonType)
                if button?.isHidden != presentsImmersiveChrome {
                    button?.isHidden = presentsImmersiveChrome
                }
            }
        }

        private func reconcileFullScreen() {
            guard let window,
                  window.isVisible,
                  transition == nil else { return }
            let isFullScreen = window.styleMask.contains(.fullScreen)
            guard isFullScreen != desiredImmersive else {
                report(isFullScreen ? .fullScreen : .windowed)
                return
            }
            guard attemptedRevision != requestRevision else { return }

            let revision = requestRevision
            attemptedRevision = revision
            transition = Transition(target: desiredImmersive, origin: .request(revision))
            report(desiredImmersive ? .entering : .exiting)
            window.toggleFullScreen(nil)

            // AppKit has no public failure notification unless the app owns the
            // window delegate. Settle a missing notification once, but never
            // toggle again for the same revision while an animation may exist.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self,
                      let currentTransition = transition,
                      case .request(let pendingRevision) = currentTransition.origin,
                      pendingRevision == revision else { return }
                transition = nil
                applyAppearance()
                let actual = window.styleMask.contains(.fullScreen)
                report(actual ? .fullScreen : .windowed)
            }
        }

        @objc private func willEnterFullScreen(_ notification: Notification) {
            if transition?.target != true {
                transition = Transition(target: true, origin: .external)
            }
            report(.entering)
        }

        @objc private func didEnterFullScreen(_ notification: Notification) {
            transition = nil
            applyAppearance()
            report(.fullScreen)
            reconcileFullScreen()
        }

        @objc private func willExitFullScreen(_ notification: Notification) {
            if transition?.target != false {
                transition = Transition(target: false, origin: .external)
            }
            report(.exiting)
        }

        @objc private func didExitFullScreen(_ notification: Notification) {
            let wasExternal: Bool
            if case .external? = transition?.origin {
                wasExternal = true
            } else {
                wasExternal = false
            }
            transition = nil
            applyAppearance()
            report(.windowed)

            if wasExternal, desiredImmersive {
                desiredImmersive = false
                requestRevision += 1
                attemptedRevision = requestRevision
                onUserExitedFullScreen()
            } else {
                reconcileFullScreen()
            }
        }

        private func report(_ phase: NativeFullScreenPhase) {
            guard lastReportedPhase != phase else { return }
            lastReportedPhase = phase
            let callback = onPhaseChange
            DispatchQueue.main.async { callback(phase) }
        }
    }
}

@MainActor
private final class WindowProbeView: NSView {
    var windowDidChange: (NSWindow?) -> Void = { _ in }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let attachedWindow = window
        DispatchQueue.main.async { [weak self, weak attachedWindow] in
            self?.windowDidChange(attachedWindow)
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
