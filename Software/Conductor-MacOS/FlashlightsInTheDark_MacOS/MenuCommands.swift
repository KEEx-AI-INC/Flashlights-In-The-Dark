import SwiftUI

struct MenuCommands: Commands {
    @ObservedObject var state: ConsoleState

    var body: some Commands {
        CommandGroup(after: .windowArrangement) {
            Button("Enter / Exit Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }
                .keyboardShortcut("f", modifiers: [.control, .command])
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save '.flashlights' Session") {
                state.saveSession()
            }
            .keyboardShortcut("s")
            Button("Save As…") {
                state.saveSessionAs()
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("Open '.flashlights' Session") {
                state.openSession()
            }
        }
        CommandMenu("Event Timeline") {
            Button("Trigger Current Event") {
                state.triggerCurrentEvent()
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(state.isTransportShortcutSuspended || state.liveTapOwnsOutputs)
            Button("Previous Event") {
                state.moveToPreviousEvent()
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .disabled(state.isTransportShortcutSuspended || state.liveTapOwnsOutputs)
            Button("Next Event") {
                state.moveToNextEvent()
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .disabled(state.isTransportShortcutSuspended || state.liveTapOwnsOutputs)
            Divider()
            Button("Jump Back 10 Events") {
                state.moveEvents(by: -10)
            }
            .keyboardShortcut(.leftArrow, modifiers: [.shift])
            .disabled(state.isTransportShortcutSuspended || state.liveTapOwnsOutputs)
            Button("Jump Ahead 10 Events") {
                state.moveEvents(by: 10)
            }
            .keyboardShortcut(.rightArrow, modifiers: [.shift])
            .disabled(state.isTransportShortcutSuspended || state.liveTapOwnsOutputs)
        }
    }
}
