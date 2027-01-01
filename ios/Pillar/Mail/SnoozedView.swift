import ComposeFeature
import GRDB
import MailFeature
import PillarStore
import PillarUI
import SwiftUI
import UIKit

struct SnoozedView: View {
    let actions: ThreadTriageActions
    var onRefresh: (() async -> Void)?
    /// Opens the thread of a tapped row.
    var onOpen: (ThreadRoute) -> Void = { _ in }

    @Environment(\.mailIsCovered) private var coveredFromAbove
    @Environment(\.mailtoArrivals) private var mailtoArrivals
    @State private var pickerCoversMail = false
    @State private var conversations: [MailStore.SnoozedConversation] = []
    @State private var readsFailed = false
    @State private var editFailed = false
    @State private var cancelling: Set<String> = []
    @State private var reschedule: MailStore.SnoozedConversation?
    @State private var timeZone = TimeZone.current

    var body: some View {
        List {
            ForEach(conversations, content: row)
        }
        .accessibilityIdentifier("snoozed-list")
        .environment(\.mailIsCovered, coveredFromAbove || pickerCoversMail)
        .overlay {
            if readsFailed {
                ContentUnavailableView("Couldn't Load Snoozed Mail", systemImage: "exclamationmark.circle")
            } else if conversations.isEmpty {
                ContentUnavailableView("No Snoozed Conversations", systemImage: "clock")
                    .accessibilityIdentifier("snoozed-empty")
            }
        }
        .navigationTitle("Snoozed")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await onRefresh?() }
        .task(id: actions.accountID) {
            conversations = []
            readsFailed = false
            do {
                let observation = MailStore.snoozedConversations(accountID: actions.accountID)
                for try await snapshot in observation.values(in: actions.mail.store.reader) {
                    conversations = snapshot
                }
            } catch {
                if !Task.isCancelled { readsFailed = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            timeZone = .current
        }
        .sheet(item: $reschedule, onDismiss: { pickerCoversMail = false }) { conversation in
            SnoozeTimePicker(returnAt: conversation.returnAt) {
                try await actions.setSnooze(conversation.id, returnAt: $0)
            }
            .onSheetCovering { pickerCoversMail = $0 }
        }
        .onChange(of: mailtoArrivals) { reschedule = nil }
        .alert("Conversation Couldn't Be Updated", isPresented: $editFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func row(_ conversation: MailStore.SnoozedConversation) -> some View {
        HStack {
            Button { onOpen(ThreadRoute(threadID: conversation.id, fromSearch: true)) } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let subject = conversation.subject {
                            Text(subject.isEmpty ? "(no subject)" : subject)
                        } else {
                            Text("Conversation Not Downloaded")
                        }
                        Text(conversation.returnAt, format: returnFormat)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Returns \(conversation.returnAt.formatted(returnFormat))"))
                            .accessibilityIdentifier("snoozed-return-\(conversation.id)")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .redactedMail()
                    .accessibilityElement(children: .combine)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("snoozed-row-\(conversation.id)")
            Menu("Snooze Actions", systemImage: "ellipsis.circle") {
                Button("Change Snooze Time…", systemImage: "clock") { reschedule = conversation }
                    .accessibilityIdentifier("snoozed-reschedule")
                Button("Cancel Snooze", systemImage: "clock.arrow.circlepath") { cancel(conversation.id) }
                    .accessibilityIdentifier("snoozed-cancel")
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .disabled(conversation.subject == nil || cancelling.contains(conversation.id))
            .accessibilityIdentifier("snoozed-actions-\(conversation.id)")
        }
    }

    private var returnFormat: Date.FormatStyle {
        Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: timeZone)
    }

    private func cancel(_ threadID: String) {
        cancelling.insert(threadID)
        Task {
            defer { cancelling.remove(threadID) }
            do {
                try await actions.setSnooze(threadID, returnAt: nil)
            } catch {
                editFailed = true
            }
        }
    }
}
