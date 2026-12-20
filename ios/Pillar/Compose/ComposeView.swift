import PillarStore
import SwiftUI

/// The compose sheet, for a new mail, a reply or a forward: From, To, Cc, Bcc, subject and a plain text body, with
/// Send and Cancel. Its logic is in
/// `ComposeModel`. The sheet covers the mail under it, and the mail written in it is mail too: each field is black
/// in a bug report's screenshot (`redactedMail()`).
struct ComposeView: View {
    @Bindable var model: ComposeModel
    /// Closes the sheet. The draft is already kept, or deleted, by then.
    let onClose: () -> Void
    @State private var asksToKeep = false
    @FocusState private var focus: ComposeModel.Field?
    /// The body's cursor, which a reply starts at the top, above the quote.
    @State private var bodySelection: TextSelection?
    /// The field names' column, which grows with the text size so "Subject" never wraps.
    @ScaledMetric(relativeTo: .body) private var labelWidth = 64

    /// Accessibility identifiers the UI tests find these by.
    enum ID {
        static let view = "compose-view"
        static let from = "compose-from"
        static let to = "compose-to"
        static let cc = "compose-cc"
        static let bcc = "compose-bcc"
        static let subject = "compose-subject"
        static let body = "compose-body"
        static let send = "compose-send"
        static let sending = "compose-sending"
        static let cancel = "compose-cancel"
        static let status = "compose-status"
        static func invalid(_ field: String) -> String { "compose-invalid-\(field)" }
    }

    var body: some View {
        VStack(spacing: 0) {
            // The sheet's own bar, outside the form, rather than a navigation bar: with the body focused and text
            // larger than the default (an English iPhone at Extra Extra Large), iOS hid a navigation bar's title and
            // buttons once the form scrolled under the keyboard, and swiping the sheet away is off once it has text,
            // so the reader was left with no Send and no way out. Only the form scrolls; this bar stays.
            header
                .background(Color(uiColor: .systemGroupedBackground))
                .zIndex(1) // over the form, whose rows can scroll up under the bar's edge
            Divider()
            Form {
                // At the top, so the keyboard never hides it.
                if let message = model.statusMessage {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.error)
                            .accessibilityIdentifier(ID.status)
                    }
                }
                Section {
                    fromRow
                    recipients("To", text: $model.to, id: ID.to, field: .to)
                    recipients("Cc", text: $model.cc, id: ID.cc, field: .cc)
                    recipients("Bcc", text: $model.bcc, id: ID.bcc, field: .bcc)
                    labelled("Subject") {
                        TextField("Subject", text: $model.subject, prompt: Text(""))
                            .focused($focus, equals: .subject)
                            .accessibilityIdentifier(ID.subject)
                            .redactedMail()
                    }
                }
                Section {
                    TextField("Message", text: $model.body, selection: $bodySelection, axis: .vertical)
                        .lineLimit(8...)
                        .focused($focus, equals: .body)
                        .accessibilityIdentifier(ID.body)
                        .redactedMail()
                }
            }
            .disabled(!model.isEditable)
            .accessibilityIdentifier(ID.view)
            .confirmationDialog("Keep this mail as a draft?", isPresented: $asksToKeep, titleVisibility: .visible) {
                Button("Keep Draft") { onClose() }
                Button("Discard Draft", role: .destructive) {
                    model.discard()
                    onClose()
                }
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        // The sheet's own fields are mail: mark them, whatever covers the inbox under it.
        .environment(\.mailIsCovered, false)
        .interactiveDismissDisabled(model.hasContent || model.isSending)
        .onChange(of: model.status) { if model.status == .sent { onClose() } }
        .onAppear(perform: placeCursor)
    }

    /// Cancel, the title and Send, in a bar that never scrolls.
    private var header: some View {
        HStack {
            leadingButton.fixedSize()
            Text(model.title)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            trailingButton.fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var leadingButton: some View {
        if case .sentFromAnother = model.status {
            Button("Done", action: onClose)
                .accessibilityIdentifier(ID.cancel)
        } else {
            Button("Cancel", action: cancel)
                .accessibilityIdentifier(ID.cancel)
                .disabled(model.isSending)
        }
    }

    @ViewBuilder private var trailingButton: some View {
        if model.isSending {
            ProgressView()
                .accessibilityLabel("Sending")
                .accessibilityIdentifier(ID.sending)
        } else {
            Button("Send") {
                // The keyboard goes, so the sheet's message shows whatever the send answers.
                focus = nil
                Task { await model.send() }
            }
            .bold()
            .disabled(!model.canSend)
            .accessibilityIdentifier(ID.send)
        }
    }

    /// A reply opens with the cursor at the start of its body, above the quote, and a forward in To. Only while the
    /// mail can still be written: a kept draft whose send may have gone opens with no keyboard.
    private func placeCursor() {
        guard model.isEditable, let field = model.openingField else { return }
        // On the next turn, once the sheet's fields are in place: a focus set while the sheet presents is lost. The
        // body's cursor is placed once it has focus, which would otherwise move it.
        Task {
            focus = field
            guard field == .body else { return }
            await Task.yield()
            bodySelection = TextSelection(insertionPoint: model.body.startIndex)
        }
    }

    /// An empty mail closes at once; one with text asks whether to keep it.
    private func cancel() {
        if model.hasContent {
            asksToKeep = true
        } else {
            model.discard()
            onClose()
        }
    }

    /// FR-21: only the account's sendable addresses, and no field to type another.
    @ViewBuilder private var fromRow: some View {
        Group {
            switch model.fromChoice {
            case .none:
                LabeledContent("From", value: "No address yet")
            case .single(let address):
                LabeledContent("From", value: ComposeModel.label(address))
            case .menu(let addresses):
                Picker("From", selection: $model.from) {
                    ForEach(addresses) { address in
                        Text(ComposeModel.label(address)).tag(Optional(address.address))
                    }
                }
                .pickerStyle(.menu)
            }
        }
        .accessibilityIdentifier(ID.from)
        .redactedMail()
    }

    private func recipients(
        _ label: String, text: Binding<String>, id: String, field: ComposeModel.Field
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            labelled(label) {
                TextField(label, text: text, prompt: Text(""))
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: field)
                    .accessibilityIdentifier(id)
                    .redactedMail()
            }
            let invalid = ComposeModel.invalidEntries(text.wrappedValue)
            if !invalid.isEmpty {
                Text("Not an address: " + invalid.joined(separator: ", "))
                    .font(.footnote)
                    .foregroundStyle(Theme.error)
                    .accessibilityIdentifier(ID.invalid(label.lowercased()))
                    .redactedMail()
            }
        }
    }

    /// A field with its name beside it, which stays once the field has text.
    private func labelled(_ label: String, @ViewBuilder field: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            field()
        }
    }
}
