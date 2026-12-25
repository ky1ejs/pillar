import PhotosUI
import PillarStore
import SwiftUI
import UniformTypeIdentifiers

/// The compose sheet, for a new mail, a reply or a forward: From, To, Cc, Bcc, subject, attachments and a plain text
/// body, with Send and Cancel. Files are attached from the system file importer and photos from the system photo
/// picker, which runs outside the app and needs no photo library permission. Its logic is in `ComposeModel`. The
/// sheet covers the mail under it, and the mail written in it is mail too: each field is black in a bug report's
/// screenshot (`redactedMail()`).
struct ComposeView: View {
    @Bindable var model: ComposeModel
    /// Closes the sheet. The draft is already kept, or deleted, by then, and the model closed (`close()`).
    let onClose: () -> Void
    @State private var asksToKeep = false
    @State private var showsDiscardError = false
    @FocusState private var focus: ComposeModel.Field?
    /// The body's cursor, which a reply starts at the top, above the quote.
    @State private var bodySelection: TextSelection?
    /// The field names' column, which grows with the text size so "Subject" never wraps.
    @ScaledMetric(relativeTo: .body) private var labelWidth = 64
    /// The least room the sending address keeps beside Cancel and Send: about a dozen characters at the text size,
    /// enough for its start and its domain's end with the ellipsis between. With less, the bar puts it on its own line.
    @ScaledMetric(relativeTo: .body) private var readableAddressWidth = 120
    @State private var importsFile = false
    @State private var picksPhotos = false
    @State private var photos: [PhotosPickerItem] = []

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
        static let attach = "compose-attach"
        #if DEBUG
        static let attachTestFile = "compose-attach-test-file"
        #endif
        static func attachment(_ index: Int) -> String { "compose-attachment-\(index)" }
        static func loadingPhoto(_ index: Int) -> String { "compose-loading-photo-\(index)" }
        static func removeAttachment(_ index: Int) -> String { "compose-remove-attachment-\(index)" }
        static func invalid(_ field: String) -> String { "compose-invalid-\(field)" }
    }

    var body: some View {
        VStack(spacing: 0) {
            // The sheet's own bar, outside the form, rather than a navigation bar: with the body focused and text
            // larger than the default (an English iPhone at Extra Extra Large), iOS hid a navigation bar's title and
            // buttons once the form scrolled under the keyboard, and swiping the sheet away is off once it has text,
            // so the reader was left with no Send and no way out. Only the form scrolls; this bar stays.
            header
                .alert("Couldn’t discard draft", isPresented: $showsDiscardError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The draft is still here. Try discarding it again.")
        }
        .background(Color(uiColor: .systemGroupedBackground))
                .zIndex(1) // over the form, whose rows can scroll up under the bar's edge
            Divider()
            ScrollViewReader { scroller in
                Form {
                    // At the top, so the keyboard never hides it, and scrolled to when it appears: a mail long enough
                    // to scroll, as one with attachments is, would otherwise leave it out of sight above.
                    if let message = model.statusMessage {
                        Section {
                            Label(message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(Theme.error)
                                .accessibilityIdentifier(ID.status)
                        }
                        .id(ID.status)
                    }
                    Section {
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
                    attachmentsSection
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
                .onChange(of: model.statusMessage) {
                    guard model.statusMessage != nil else { return }
                    withAnimation { scroller.scrollTo(ID.status, anchor: .top) }
                }
            }
            .confirmationDialog("Keep this mail as a draft?", isPresented: $asksToKeep, titleVisibility: .visible) {
                Button("Keep Draft") { close() }
                Button("Discard Draft", role: .destructive, action: discard)
            } message: {
                if let note = model.keepDraftNote { Text(note) }
            }
        }
        .alert("Couldn’t discard draft", isPresented: $showsDiscardError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The draft is still here. Try discarding it again.")
        }
        .background(Color(uiColor: .systemGroupedBackground))
        // The sheet's own fields are mail: mark them, whatever covers the inbox under it.
        .environment(\.mailIsCovered, false)
        .interactiveDismissDisabled(model.asksBeforeClosing || model.isSending)
        .onChange(of: model.status) { if model.status == .sent { close() } }
        .onAppear(perform: placeCursor)
        .fileImporter(
            isPresented: $importsFile, allowedContentTypes: [.item], allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { model.attachFile(at: url) }
        }
        .photosPicker(
            isPresented: $picksPhotos, selection: $photos, matching: .images, preferredItemEncoding: .compatible)
        .onChange(of: photos) { attachPhotos() }
    }

    /// The attachments, one row each with its name, its size or how its download is going, and a remove button,
    /// then a row for each photo still loading. Nothing while there are none, so a reply's body sits where it did.
    @ViewBuilder private var attachmentsSection: some View {
        if !model.attachments.isEmpty || !model.loadingPhotos.isEmpty {
            Section {
                ForEach(Array(model.attachments.enumerated()), id: \.element.id) { index, attachment in
                    attachmentRow(attachment, index: index)
                }
                ForEach(Array(model.loadingPhotos.enumerated()), id: \.element) { index, _ in
                    loadingPhotoRow(index: index)
                }
            }
        }
    }

    /// The Attach menu, in the sheet's bar beside Send, so it stays in reach however the form is scrolled and
    /// whatever the keyboard covers. Attaching puts the keyboard away, so the new row shows.
    private var attachMenu: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") {
                focus = nil
                picksPhotos = true
            }
            Button("Choose File", systemImage: "folder") {
                focus = nil
                importsFile = true
            }
            #if DEBUG
            if AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: ProcessInfo.processInfo.arguments)
                != nil {
                Button("Attach Test File", systemImage: "hammer") {
                    focus = nil
                    model.attachTestFile()
                }
                    .accessibilityIdentifier(ID.attachTestFile)
            }
            #endif
        } label: {
            Label("Attach", systemImage: "paperclip")
                .labelStyle(.iconOnly)
        }
        .disabled(!model.isEditable)
        .accessibilityIdentifier(ID.attach)
    }

    private func attachmentRow(_ attachment: DraftAttachment, index: Int) -> some View {
        let state = model.attachmentStates[attachment.id]
        return HStack(spacing: 12) {
            Image(systemName: AttachmentRow.systemImage(mimeType: attachment.mimeType, filename: attachment.filename))
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(model.detail(of: attachment))
                    .font(.footnote)
                    .foregroundStyle(state == .needsConnection || state == .failed ? Theme.error : .secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(ID.attachment(index))
            .redactedMail()
            Spacer(minLength: 0)
            if state == .fetching {
                ProgressView()
            }
            Button {
                model.removeAttachment(attachment.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove \(attachment.filename)")
            .accessibilityIdentifier(ID.removeAttachment(index))
        }
    }

    /// A photo still loading: a row with a spinner, which says why Send is off.
    private func loadingPhotoRow(index: Int) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "photo")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Photo")
                Text(ComposeModel.loadingPhotoDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(ID.loadingPhoto(index))
            Spacer(minLength: 0)
            ProgressView()
        }
    }

    /// Hands the photos the picker returned to the model, which loads each as its data in a type Mail can open
    /// (`.compatible` encoding turns HEIC into JPEG), then clears the selection so the same photo can be picked again.
    private func attachPhotos() {
        let picked = photos
        guard !picked.isEmpty else { return }
        photos = []
        model.attachPhotos(picked.map { item in
            ComposeModel.PickedPhoto(type: item.supportedContentTypes.first { $0.conforms(to: .image) } ?? .jpeg) {
                try? await item.loadTransferable(type: Data.self)
            }
        })
    }

    /// Closes the model, which stops any photo still loading, then the sheet.
    private func close() {
        model.close()
        onClose()
    }

    /// Cancel, the sending address, Attach and Send, in a bar that never scrolls. The address takes whatever room
    /// Cancel, Attach and Send leave, and truncates in the middle, so a long one never pushes them off the bar. When
    /// that room can't show `readableAddressWidth` of it, as at accessibility text sizes, where the buttons alone
    /// take most of the bar, the address moves to a line of its own under them, so the reader can still tell which
    /// address the mail goes from without opening the menu (PILLAR-213).
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            // The whole address fits beside the buttons.
            barOnOneLine(addressWidth: nil)
            // Enough of the address to read, its start and its domain's end, fits beside them.
            barOnOneLine(addressWidth: readableAddressWidth)
            // Neither fits: Cancel, Attach and Send on one line, the address on the next, across the bar.
            VStack(spacing: 8) {
                HStack {
                    // At the largest sizes the three buttons are wider than the bar: Cancel's label shrinks a little
                    // instead, so the row keeps its margins and a gap before Attach.
                    leadingButton.lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 8)
                    attachMenu.fixedSize()
                    trailingButton.fixedSize()
                }
                fromControl
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    /// The bar on one line, with the address between Cancel and Attach. `addressWidth` is the least room the address
    /// needs there, and nil asks for room for all of it: `ViewThatFits` takes this line only when that room is left.
    private func barOnOneLine(addressWidth: CGFloat?) -> some View {
        HStack {
            leadingButton.fixedSize()
            fromControl
                .frame(minWidth: addressWidth, idealWidth: addressWidth, maxWidth: .infinity)
            attachMenu.fixedSize()
            trailingButton.fixedSize()
        }
    }

    @ViewBuilder private var leadingButton: some View {
        if model.status == .queued || model.isSentFromAnother {
            Button("Done", action: close)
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

    /// An empty mail closes at once; one with text, or a photo still loading, asks whether to keep it.
    private func cancel() {
        if model.asksBeforeClosing {
            asksToKeep = true
        } else {
            discard()
        }
    }

    private func discard() {
        do {
            try model.discard()
            onClose()
        } catch {
            showsDiscardError = true
        }
    }

    /// FR-21: the sending address, in the bar. With two or more sendable addresses it is a menu of them and no field
    /// to type another; with one it is plain text; with none it says so. The one element reads "From" to VoiceOver
    /// with the address as its value, and is mail in a bug report's screenshot.
    @ViewBuilder private var fromControl: some View {
        Group {
            switch model.fromChoice {
            case .none, .single:
                fromText(model.fromText)
            case .menu(let addresses):
                Menu {
                    Picker("From", selection: $model.from) {
                        ForEach(addresses) { address in
                            Text(ComposeModel.label(address)).tag(Optional(address.address))
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        fromText(model.fromText)
                        Image(systemName: "chevron.down")
                            .font(.footnote.weight(.semibold))
                    }
                }
                .disabled(!model.isEditable)
            }
        }
        .accessibilityLabel("From")
        .accessibilityValue(model.fromText)
        .accessibilityIdentifier(ID.from)
        .redactedMail()
    }

    private func fromText(_ text: String) -> some View {
        Text(text)
            .lineLimit(1)
            .truncationMode(.middle)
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
