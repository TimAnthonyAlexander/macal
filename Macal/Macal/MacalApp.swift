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
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") {
                openWindow.compose(.new(accountID: model.defaultComposeAccountID()), model: model)
            }
            .keyboardShortcut(newMessageShortcut)
            .disabled(model.accounts.isEmpty)
            Button("Get New Mail") { model.refresh() }
                .keyboardShortcut("n", modifiers: [.shift, .command])
                .disabled(model.accounts.isEmpty)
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
        CommandGroup(replacing: .sidebar) {
            Button(model.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                model.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandGroup(before: .toolbar) {
            // ⌘1 to ⌘5 pick the sidebar items. The calendar's Day/Week/Month use ⌥⌘1/2/3.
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
    /// ⌫ and the other keys never act on mail from a compose or settings window.
    private func commands(_ commands: [MailCommand]) -> some View {
        ForEach(commands, id: \.self) { command in
            Button(command.title(mail)) {
                guard let mail else { return }
                command.run(mail) { openWindow.compose($0, model: model) }
            }
            .keyboardShortcut(command.shortcut)
            .disabled(!command.isEnabled(mail))
        }
    }
}
