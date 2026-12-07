import SwiftUI

struct SnapshotExplorerCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Add Mounted Share…") { model.chooseMountedShare() }
                .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            Button("Reload This Folder") { model.refreshFolder() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.currentShare == nil)
        }

        CommandMenu("Navigate") {
            Button("Back") { model.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!model.canGoBack)
            Button("Forward") { model.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!model.canGoForward)
            Divider()
            Button("Newer Version") { model.stepSnapshot(older: false) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(!model.canStepSnapshot(older: false))
            Button("Older Version") { model.stepSnapshot(older: true) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(!model.canStepSnapshot(older: true))
            Button("Present") { model.selectSnapshot(id: nil) }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(model.currentShare == nil)
        }

        CommandMenu("Item") {
            Button("Open") {
                if let item = model.selectedItems.first, model.selectedItems.count == 1 {
                    model.open(item)
                }
            }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(model.isChangingVersion || model.selectedItems.count != 1)
            Button("Show in Finder") { model.showInFinder() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(model.isChangingVersion || model.selectedItemIDs.isEmpty)
            Divider()
            Button("Copy To…") { model.beginCopyTo() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(!model.canRecover)
            Button("Restore to Original Location…") { model.beginRestoreToOriginalLocation() }
                .disabled(!model.canRecover)
        }
    }
}
