import PhotosUI
import PillarStore
import SwiftUI
import UniformTypeIdentifiers

/// The compose sheet, for a new mail, a reply or a forward, in the Focus layout (decision 0090): a bar with Cancel,
/// From and Send, then To, Cc and Bcc on demand, the subject, attachments and a plain text message that fills the rest
/// of the sheet. Files are attached from the system file importer and photos from the system photo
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
    /// The recipient names' column, which grows with the text size so "Bcc" never wraps.
    @ScaledMetric(relativeTo: .body) private var labelWidth = 40
    /// The least room the sending address keeps beside Cancel and Send: about a dozen characters at the text size,
    /// enough for its start and its domain's end with the ellipsis between. With less, the bar puts it on its own line.
    @ScaledMetric(relativeTo: .body) private var readableAddressWidth = 120
    /// The space above and below each row's text, which grows with the text size. At the default size it keeps the
    /// To and subject rows within 88 points together (decision 0090).
    @ScaledMetric(relativeTo: .body) private var rowPadding = 9
    /// The rows' and separators' inset from the sheet's edges.
    private let margin: CGFloat = 16
    /// The scrolling area's height, and the height of everything above the message, which the message fills under.
    @State private var viewportHeight: CGFloat = 0
    @State private var fieldsHeight: CGFloat = 0
    /// The keyboard's top in the window while it is up, from the keyboard's own frame, which counts its suggestion
    /// bar; the scrolling area's bottom in the window; and the sheet's bottom safe area. The scrolling area's bottom
    /// inset is worked out from these (`bottomInset`) rather than left to the keyboard's safe area, which on an iPhone
    /// Duo left the area's visible bottom below the top of the suggestion bar, and the line being written under it.
    @State private var keyboardTop: CGFloat?
    @State private var scrollBottom: CGFloat = 0
    @State private var bottomSafeArea: CGFloat = 0
    /// Points per pixel, which the scrolling area's measurements are rounded to (`onPixels`).
    @Environment(\.displayScale) private var displayScale
    /// The text size, which at accessibility sizes moves each recipient row's name above its field (`recipients`).
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Where the scrolling area is scrolled to, which the sheet sets to keep the message's end in view.
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    /// The message field's height, which grows a line at a time as it is written.
    @State private var messageHeight: CGFloat = 0
    /// The bottom in the window of the message's line with the cursor (`messageCaret`), which the sheet keeps above the
    /// keyboard while the message is written anywhere but its end, as a reply is above its quote. And its bottom in the
    /// scrolling content, which a scroll doesn't move: the sheet follows that line only when this changes, as it is
    /// typed on or the cursor moves, so it never scrolls back a scroll the reader makes.
    @State private var caretBottom: CGFloat = 0
    @State private var caretInContent: CGFloat = 0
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
        static let toRow = "compose-to-row"
        static let toSummary = "compose-to-summary"
        static let subjectRow = "compose-subject-row"
        static let copyFields = "compose-copy-fields"
        /// The message's end, which the sheet scrolls to while it is written there, and which the UI tests find in
        /// the fake-data mode of a Debug build.
        static let messageEnd = "compose-message-end"
        /// Under the message's line with the cursor, likewise.
        static let messageCaret = "compose-message-caret"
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
            // The sheet's own bar, outside the scrolling area, rather than a navigation bar: with the body focused and
            // text larger than the default (an English iPhone at Extra Extra Large), iOS hid a navigation bar's title
            // and buttons once the form scrolled under the keyboard, and swiping the sheet away is off once it has
            // text, so the reader was left with no Send and no way out. Only the fields scroll; this bar stays.
            header
                .zIndex(1) // over the fields, which can scroll up under the bar's edge
            Divider()
            ScrollViewReader { scroller in
                ScrollView {
                    // The Focus layout (decision 0090): To, then Cc and Bcc on demand, the subject, any attachments,
                    // and the message, which fills whatever height is left. One scrolling column, so the rows above
                    // the message scroll away with it.
                    VStack(alignment: .leading, spacing: 0) {
                        fields
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldsHeight = $0 }
                        message
                    }
                    .foregroundStyle(Theme.textPrimary)
                    .coordinateSpace(.named(ID.view))
                }
                .onGeometryChange(for: CGFloat.self) { [scale = displayScale] in
                    Self.onPixels($0.size.height, scale)
                } action: { viewportHeight = $0 }
                // The area's only bottom inset is this one: the system's are ignored, the keyboard's for the whole
                // sheet below and the home indicator's here, so what is scrolled to the bottom is above the keyboard.
                .safeAreaPadding(.bottom, bottomInset)
                .onGeometryChange(for: CGFloat.self) { [scale = displayScale] in
                    Self.onPixels($0.frame(in: .global).maxY, scale)
                } action: { scrollBottom = $0 }
                .ignoresSafeArea(.container, edges: .bottom)
                // Any height, however small the proposal. The bottom inset is padding, so without this the area
                // could be no shorter than the keyboard's cover, and with it the bar and Divider the sheet's column
                // could be no shorter than the bar plus that cover. With the keyboard up iOS fits that least height
                // into the room above the keyboard, and at accessibility text sizes the bar is tall enough that it
                // didn't fit: the column was moved up by half the excess, the bar's top past the sheet's, and a tap
                // on Cancel's middle could miss it. The area is always given the room under the bar, never less.
                .frame(minHeight: 0, maxHeight: .infinity)
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) {
                    // In the screen's coordinates, which are the window's: the app is iPhone only, where its window
                    // fills the screen.
                    guard let frame = $0.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                    keyboardTop = frame.minY
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    keyboardTop = nil
                }
                .disabled(!model.isEditable)
                .accessibilityIdentifier(ID.view)
                .onChange(of: model.statusMessage) {
                    guard model.statusMessage != nil else { return }
                    withAnimation { scroller.scrollTo(ID.status, anchor: .top) }
                }
                // The message grows inside the sheet's scrolling column, which doesn't follow the cursor on its own:
                // keep the line being written in view above the keyboard, the message's end while it is written
                // there. When the text changes, again once the field has taken its new height, which can come some
                // turns after the keystroke on a busy machine, when the keyboard's cover changes, and when the line
                // with the cursor moves.
                .scrollPosition($scrollPosition)
                .onChange(of: model.body) { followTheCursor() }
                .onChange(of: messageHeight) { followTheCursor() }
                .onChange(of: bottomInset) { followTheCursor() }
                .onChange(of: caretInContent) { followTheCaret() }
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
        // The sheet's bottom safe area without the keyboard's, which the scrolling area takes in its own inset.
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomSafeArea = $0 }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(Theme.background)
        // The sheet's own fields are mail: mark them, whatever covers the inbox under it.
        .environment(\.mailIsCovered, false)
        .interactiveDismissDisabled(model.asksBeforeClosing || model.isSending)
        .onChange(of: model.status) { if model.status == .sent { close() } }
        .onChange(of: focus) { model.focusMoved(to: focus) }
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

    /// Everything above the message: the send's status, the recipient rows, the subject and the attachments, each
    /// row with a separator under it, as the mockup draws them, and no grouped-form insets or cards.
    @ViewBuilder private var fields: some View {
        VStack(alignment: .leading, spacing: 0) {
            // At the top, so the keyboard never hides it, and scrolled to when it appears: a mail long enough to
            // scroll would otherwise leave it out of sight above.
            if let message = model.statusMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, margin)
                    .padding(.vertical, rowPadding)
                    .accessibilityIdentifier(ID.status)
                    .id(ID.status)
                separator
            }
            recipients(
                "To", text: $model.to, id: ID.to, field: .to, collapsed: model.toIsCollapsed
            ) { copyFieldsControl }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(ID.toRow)
            separator
            if model.isShown(.cc) {
                recipients("Cc", text: $model.cc, id: ID.cc, field: .cc, collapsed: false) { EmptyView() }
                separator
            }
            if model.isShown(.bcc) {
                recipients("Bcc", text: $model.bcc, id: ID.bcc, field: .bcc, collapsed: false) { EmptyView() }
                separator
            }
            if model.isShown(.subject) {
                // No label: the placeholder says what it is, and the heavier style sets it apart from the message.
                TextField("Subject", text: $model.subject, prompt: Text("Subject").foregroundStyle(Theme.textSecondary))
                    .font(.title3.weight(.semibold))
                    .focused($focus, equals: .subject)
                    .submitLabel(.next)
                    .onSubmit { moveToNextField(from: .subject) }
                    .accessibilityIdentifier(ID.subject)
                    .redactedMail()
                    .padding(.horizontal, margin)
                    .padding(.vertical, rowPadding)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(ID.subjectRow)
                separator
            }
            attachmentRows
        }
    }

    /// The message: left-aligned plain text that takes the rest of the sheet's height, so a tap anywhere under the
    /// text puts the cursor in it. It grows as it is written and scrolls with the rows above it.
    private var message: some View {
        TextField("Message", text: $model.body, selection: $bodySelection, axis: .vertical)
            .focused($focus, equals: .body)
            .accessibilityIdentifier(ID.body)
            .redactedMail()
            .padding(.horizontal, margin)
            .padding(.vertical, rowPadding)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { messageHeight = $0 }
            .overlay(alignment: .bottom) { marker(ID.messageEnd, "End of message") }
            .overlay(alignment: .topLeading) { caretLine }
            // Down to the bottom inset, not the area's bottom, so a message shorter than what shows doesn't scroll.
            .frame(
                maxWidth: .infinity, minHeight: max(viewportHeight - bottomInset - fieldsHeight, 0),
                alignment: .topLeading)
            .background {
                // Behind the field, so a tap on its text still places the cursor where it lands.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focus = .body }
                    .accessibilityHidden(true)
            }
    }

    /// The message's text up to the cursor, laid out as the field lays it out but not drawn, with a marker under its
    /// last line: the line with the cursor, which the sheet scrolls to while it is under the keyboard. The zero-width
    /// space gives a line just begun, after a return, its height.
    private var caretLine: some View {
        Text(textBeforeCaret + "\u{200B}")
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, margin)
            .padding(.vertical, rowPadding)
            .hidden()
            .overlay(alignment: .bottom) {
                marker(ID.messageCaret, "Line with the cursor")
                    .onGeometryChange(for: CGFloat.self) { [scale = displayScale] in
                        Self.onPixels($0.frame(in: .global).maxY, scale)
                    } action: { caretBottom = $0 }
                    .onGeometryChange(for: CGFloat.self) { [scale = displayScale] in
                        Self.onPixels($0.frame(in: .named(ID.view)).maxY, scale)
                    } action: { caretInContent = $0 }
            }
            .allowsHitTesting(false)
    }

    /// The message's text before its cursor, or all of it with no selection known or one past the text's end.
    private var textBeforeCaret: String {
        guard case .selection(let range) = bodySelection?.indices, range.upperBound <= model.body.endIndex else {
            return model.body
        }
        return String(model.body[..<range.upperBound])
    }

    /// A point the sheet scrolls to: the message's end or the line with its cursor. Hidden from VoiceOver; in the
    /// fake-data mode of a Debug build it is an element the UI tests find, to tell whether that point is in view,
    /// which the field's own frame, clipped to what shows, can't.
    @ViewBuilder private func marker(_ id: String, _ label: String) -> some View {
        let anchor = Color.clear
            .frame(height: 1)
            .id(id)
        #if DEBUG
        if AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: ProcessInfo.processInfo.arguments) != nil {
            anchor
                .accessibilityElement()
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        } else {
            anchor.accessibilityHidden(true)
        }
        #else
        anchor.accessibilityHidden(true)
        #endif
    }

    /// Scrolls the message's end to the bottom of what shows, while the message is written there. Through the
    /// scrolling area's position, which is state, so the scroll is made in the next update, from that update's layout:
    /// a `ScrollViewProxy.scrollTo` sent from a task used whatever layout was there, which on a busy machine could be
    /// a line or more behind the field, and left the last line under the keyboard. Written anywhere else, the sheet
    /// follows the line with the cursor instead (`followTheCaret`).
    private func followTheCursor() {
        guard focus == .body else { return }
        if isTypingAtTheEnd {
            scrollPosition.scrollTo(id: ID.messageEnd, anchor: .bottom)
        } else {
            followTheCaret()
        }
    }

    /// Scrolls the line with the cursor to the bottom of what shows once it is below it, as a reply written above its
    /// quote grows past the keyboard's top. Only then, so the sheet doesn't move while that line shows.
    private func followTheCaret() {
        guard focus == .body, !isTypingAtTheEnd, caretBottom > scrollBottom - bottomInset else { return }
        scrollPosition.scrollTo(id: ID.messageCaret, anchor: .bottom)
    }

    /// `value` rounded to the nearest pixel. The scrolling area's height and bottom are measured this way: at
    /// accessibility text sizes the bar above it can end a fraction of a pixel off the grid, and its position then
    /// differed in the last bit from one layout to the next. Each such change set the bottom inset, which laid the
    /// sheet out again, and the main thread never went idle.
    nonisolated private static func onPixels(_ value: CGFloat, _ scale: CGFloat) -> CGFloat {
        guard scale > 0 else { return value }
        return (value * scale).rounded() / scale
    }

    /// The scrolling area's bottom inset: as far as the keyboard reaches up over it while it is up, and a pixel more,
    /// and never less than the sheet's bottom safe area, which keeps the last line clear of the home indicator. The
    /// pixel keeps the message's end clear of the keyboard's top: scrolled to the inset's edge exactly, it could land
    /// a rounding error under it.
    private var bottomInset: CGFloat {
        guard let keyboardTop else { return bottomSafeArea }
        let pixel = displayScale > 0 ? 1 / displayScale : 1
        return max(scrollBottom - keyboardTop + pixel, bottomSafeArea)
    }

    /// Whether the message's cursor is at its end, with nothing but white space after it, as it is while a message is
    /// written line after line. White space, because the selection can be a keystroke behind the text: just after a
    /// return, the new line break is still after the cursor. With no selection known, or one past the text's end, as
    /// it is for a moment after text is deleted, it is taken to be: `utf16Offset(in:)` traps on an index past the end.
    private var isTypingAtTheEnd: Bool {
        guard case .selection(let range) = bodySelection?.indices, range.upperBound < model.body.endIndex else {
            return true
        }
        let offset = max(range.upperBound.utf16Offset(in: model.body), 0)
        return model.body.utf16.dropFirst(offset).allSatisfy { [0x20, 0x09, 0x0A, 0x0D].contains($0) }
    }

    /// The Cc/Bcc control at the To row's trailing edge. It opens or closes the Cc and Bcc rows, and says which of
    /// them hold addresses and how many, so a draft that opens with them closed still shows what it sends to.
    private var copyFieldsControl: some View {
        Button(model.copyIndicator) {
            model.toggleCopyFields()
            if model.showsCopyFields {
                // On the next turn, once the Cc row is in place: a focus set before its field exists is lost.
                Task {
                    await Task.yield()
                    focus = .cc
                }
            } else if let field = focus, !model.staysWithoutCursor(field) {
                focus = .to
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
        .fixedSize()
        .accessibilityLabel(model.copyIndicator)
        .accessibilityHint(model.showsCopyFields ? "Hides the Cc and Bcc fields" : "Shows the Cc and Bcc fields")
        .accessibilityIdentifier(ID.copyFields)
    }

    /// A row's separator, inset from the sheet's edges as the mockup draws it.
    private var separator: some View {
        Divider()
            .padding(.horizontal, margin)
    }

    /// The attachments, one row each with its name, its size or how its download is going, and a remove button,
    /// then a row for each photo still loading, above the message. Nothing while there are none, so a reply's message
    /// sits where it did.
    @ViewBuilder private var attachmentRows: some View {
        ForEach(Array(model.attachments.enumerated()), id: \.element.id) { index, attachment in
            attachmentRow(attachment, index: index)
                .padding(.horizontal, margin)
                .padding(.vertical, rowPadding)
            separator
        }
        ForEach(Array(model.loadingPhotos.enumerated()), id: \.element) { index, _ in
            loadingPhotoRow(index: index)
                .padding(.horizontal, margin)
                .padding(.vertical, rowPadding)
            separator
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

    /// A reply opens with the cursor at the start of its body, above the quote, and a forward or new mail in To. Only while the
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

    /// The Next key: the cursor moves on to the next field the sheet shows, with what was typed left in place.
    private func moveToNextField(from field: ComposeModel.Field) {
        focus = model.nextField(after: field)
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

    /// A recipient row: its name, the field, and `trailing` at its end, with a line under the field naming any
    /// entry that isn't an address. At accessibility text sizes the name and `trailing` sit on a line above the field.
    private func recipients(
        _ label: String, text: Binding<String>, id: String, field: ComposeModel.Field, collapsed: Bool,
        @ViewBuilder trailing: () -> some View
    ) -> some View {
        // The field's name stays once it has text. VoiceOver reads it as the field's label.
        let name = Text(label)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityHidden(true)
        // To grows to as many lines as its addresses need, so none is cut off the edge; Cc and Bcc stay one line.
        let input = TextField(label, text: text, prompt: Text(""), axis: field == .to ? .vertical : .horizontal)
            .keyboardType(.emailAddress)
            .textContentType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .submitLabel(.next)
            .onSubmit { moveToNextField(from: field) }
            // To wraps over lines (a vertical axis), where Return types a line break rather than submitting: take the
            // break out and move on, as Next does in the other fields.
            .onChange(of: text.wrappedValue) {
                guard field == .to, text.wrappedValue.contains(where: \.isNewline) else { return }
                text.wrappedValue.removeAll(where: \.isNewline)
                moveToNextField(from: field)
            }
            .accessibilityIdentifier(id)
            .redactedMail()
        // While To isn't edited it is one line: the first recipient and the count of the others, then a chevron. A tap
        // anywhere on it expands To and puts the cursor there. VoiceOver reads "To", every address, and a button.
        let summary = Button {
            model.expandTo()
            // On the next turn, once the field is in place: a focus set before it exists is lost.
            Task {
                await Task.yield()
                focus = field
            }
        } label: {
            HStack {
                Text(model.toSummary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(model.toAddresses)
        .accessibilityHint("Shows every recipient")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(ID.toSummary)
        .redactedMail()
        return VStack(alignment: .leading, spacing: 4) {
            if dynamicTypeSize.isAccessibilitySize {
                // At accessibility sizes the name's column and the Cc/Bcc control leave the field no room on one
                // line, and at the largest they were wider than the sheet, which pushed everything in it, the bar
                // too, past the sheet's edges. The name and the control go on a line above the field instead.
                HStack(alignment: .firstTextBaseline) {
                    name
                    Spacer(minLength: 8)
                    trailing()
                }
                if collapsed { summary } else { input }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    name.frame(width: labelWidth, alignment: .leading)
                    if collapsed { summary } else { input }
                    trailing()
                }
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
        .padding(.horizontal, margin)
        .padding(.vertical, rowPadding)
    }
}
