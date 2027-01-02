import SwiftUI

/// The Mailbox menu. Get New Mail is Shift-Command-N, as in Apple Mail: Command-N is New Message's, which the Message menu
/// takes.
struct MailboxCommands: Commands {
    let schedule: SyncSchedule

    var body: some Commands {
        CommandMenu("Mailbox") {
            Button("Get New Mail") { Task { await schedule.getNewMail() } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!schedule.canGetNewMail)
        }
    }
}
