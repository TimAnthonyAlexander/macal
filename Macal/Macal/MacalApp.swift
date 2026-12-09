import AppKit
import SwiftUI

@main
struct MacalApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("Macal", id: "main") {
            MainWindow()
                .environment(delegate.model)
                .frame(minWidth: 880, minHeight: 520)
        }
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .commands { MacalCommands(model: delegate.model) }

        WindowGroup("New Message", id: ComposeWindow.sceneID, for: UUID.self) { $id in
            ComposeWindow(id: id)
                .environment(delegate.model)
        }
        .defaultSize(width: 720, height: 620)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(delegate.model)
        }
    }
}

/// Owns the app model so the sync engine starts at launch and stops before quitting,
/// independent of whether the main window is open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel.live()
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        let model = model
        Task { @MainActor in
            // Messages waiting for Undo Send go out now, open compose windows are saved as
            // drafts. Only what failed is asked about.
            let (sendFailures, unsavedDrafts) = await model.prepareToQuit()
            if !sendFailures.isEmpty || !unsavedDrafts.isEmpty,
               !Self.confirmQuit(sendFailures: sendFailures, unsavedDrafts: unsavedDrafts.count) {
                isTerminating = false
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            var replied = false
            let reply = {
                guard !replied else { return }
                replied = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            // Let the engine log out of its IMAP sessions, but never hold up quitting for more
            // than a second: the connections close with the process anyway. (A task group would
            // not work here: it waits for every child, so a slow stop() delayed quitting.)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reply() }
            await model.stop()
            reply()
        }
        return .terminateLater
    }

    /// Asks whether to quit although messages could not be sent or saved.
    private static func confirmQuit(sendFailures: [SendQueue.Failure], unsavedDrafts: Int) -> Bool {
        let alert = NSAlert()
        if let failure = sendFailures.first, sendFailures.count == 1, unsavedDrafts == 0 {
            let subject = failure.subject.isEmpty ? "No Subject" : failure.subject
            alert.messageText = "“\(subject)” couldn’t be sent."
            alert.informativeText = "\(failure.message)\n\nIf you quit now, the message is lost."
        } else if sendFailures.isEmpty {
            alert.messageText = unsavedDrafts == 1
                ? "A message couldn’t be saved as a draft."
                : "\(unsavedDrafts) messages couldn’t be saved as drafts."
            alert.informativeText = "If you quit now, the unsaved text is lost."
        } else {
            alert.messageText = "Some messages couldn’t be sent or saved."
            alert.informativeText = (sendFailures.map(\.message) + ["If you quit now, they are lost."])
                .joined(separator: "\n\n")
        }
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }
}

struct MacalCommands: Commands {
    let model: AppModel

    @FocusedValue(\.mailController) private var mail
    @FocusedValue(\.composeModel) private var compose
    @FocusedValue(\.composeActions) private var composeActions
    @FocusedValue(\.commandPalette) private var palette
    @FocusedValue(\.calendarCommands) private var calendar
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(AppCommand.newMessage.title) {
                AppCommand.newMessage.run(model) { openWindow.compose($0, model: model) }
            }
            .keyboardShortcut(newMessageShortcut)
            .disabled(!AppCommand.newMessage.isEnabled(model))
            Button(AppCommand.getNewMail.title) {
                AppCommand.getNewMail.run(model) { openWindow.compose($0, model: model) }
            }
            .keyboardShortcut("n", modifiers: [.shift, .command])
            .disabled(!AppCommand.getNewMail.isEnabled(model))
        }
        CommandMenu("Message") {
            Button("Send") { composeActions?.send() }
                .keyboardShortcut("d", modifiers: [.shift, .command])
                .disabled(compose?.canSend != true)
            Button("Delete Draft") { composeActions?.deleteDraft() }
                .disabled(compose?.isEditable != true)
            Divider()
            commands(MailCommand.respond)
            Divider()
            commands(MailCommand.move)
            Divider()
            commands(MailCommand.mark)
        }
        CommandGroup(after: .pasteboard) {
            // Only while the calendar grid has focus. Cut, Copy, Paste and Delete above act on
            // its events through the grid's own handlers.
            if let calendar {
                Button("Duplicate") { calendar.duplicate?() }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(calendar.duplicate == nil)
            }
        }
        CommandGroup(before: .textEditing) {
            // ⌘F stays Find in the reader.
            Button("Search Mail") { mail?.beginSearch() }
                .keyboardShortcut("f", modifiers: [.option, .command])
                .disabled(mail == nil)
        }
        CommandGroup(replacing: .sidebar) {
            Button(model.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                model.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandGroup(before: .toolbar) {
            // A main-window feature, disabled while any other window is key. In a compose
            // window ⌘K is Add Link: its text view handles the key before the menu sees it.
            // (It lives here because a group placed before the replaced .sidebar group is
            // dropped from the menu.)
            Button("Command Palette…") { model.palette.toggle(mail: mail) }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(palette == nil || compose != nil)
            Divider()
            // ⌘1 to ⌘6 pick the sidebar items. The calendar's Day/Week/Month use ⌥⌘1/2/3.
            ForEach(Array(SidebarSelection.allCases.enumerated()), id: \.element) { index, item in
                Button(item.title) { model.selection = item }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
            Divider()
        }
    }

    /// ⌘N is New Event while the calendar is in front, as in Apple's Calendar.
    private var newMessageShortcut: KeyboardShortcut? {
        model.selection == .calendar && compose == nil ? nil : KeyboardShortcut("n", modifiers: .command)
    }

    /// Menu items for the selection of the key main window; disabled anywhere else, so
    /// ⌫ and the other keys never act on mail from a compose or settings window. Disabled
    /// while the command palette is open too, so ⌫ edits its field instead of trashing mail.
    private func commands(_ commands: [MailCommand]) -> some View {
        ForEach(commands, id: \.self) { command in
            Button(command.title(mail)) {
                guard let mail else { return }
                command.run(mail) { openWindow.compose($0, model: model) }
            }
            .keyboardShortcut(command.shortcut)
            .disabled(!command.isEnabled(mail) || model.palette.isPresented)
        }
    }
}
