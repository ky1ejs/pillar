import ComposeFeature
import PhotosUI
#if DEBUG
import PillarRoot
#endif
import PillarStore
import PillarUI
import SwiftUI
import UniformTypeIdentifiers

/// The compose sheet, for a new mail, a reply or a forward, in the Focus layout (decision 0090): a bar with Cancel,
/// From and Send, then To, Cc and Bcc on demand, the subject, a plain text message that fills the rest of the sheet,
/// and previews of the attachments under it. A bar at the sheet's bottom, directly above the keyboard while the
/// message is written (PILLAR-210), attaches files from the system file importer and photos from the system photo
/// picker, which runs outside the app and needs no photo library permission. Its logic is in `ComposeModel`. The
/// mail written in it is mail too: each field is black in a bug report's screenshot (`redactedMail()`). So is the mail
/// that shows around the sheet, which `onSheetCovering` paints where the sheet is presented.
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
    /// The most lines the subject wraps onto before it scrolls within itself.
    private static let subjectLines = 4
    /// The scrolling area's height, and the height of everything above the message, which the message fills under.
    @State private var viewportHeight: CGFloat = 0
    @State private var fieldsHeight: CGFloat = 0
    /// The attachments' previews under the message, whose height the message leaves them, and the attachment bar's.
    @State private var attachmentsHeight: CGFloat = 0
    @State private var attachmentBarHeight: CGFloat = 0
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
        /// The attachment bar at the sheet's bottom, and its controls.
        static let attachmentBar = "compose-attachment-bar"
        static let photos = "compose-photos"
        static let files = "compose-files"
        static let dismissKeyboard = "compose-dismiss-keyboard"
        #if DEBUG
        static let attachTestFile = "compose-attach-test-file"
        #endif
        /// Where the sheet scrolls to when an attachment or a loading photo is added: its preview.
        static func preview(_ id: UUID) -> String { "compose-preview-\(id.uuidString)" }
        static func invalid(_ field: String) -> String { "compose-invalid-\(field)" }
        static func notice(_ field: String) -> String { "compose-notice-\(field)" }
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
                    // The Focus layout (decision 0090): To, then Cc and Bcc on demand, the subject, the message, which
                    // fills whatever height is left, and the attachments' previews under it. One scrolling column, so
                    // the rows above the message scroll away with it.
                    VStack(alignment: .leading, spacing: 0) {
                        fields
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldsHeight = $0 }
                        if !model.isUnderSuggestions(.body) {
                            message
                            attachmentPreviews
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { attachmentsHeight = $0 }
                        }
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
                // Over the area's bottom, so the area keeps its frame and its inset takes the bar's height in. After
                // the area's identifier and its `disabled`, which would otherwise reach the bar's controls too.
                .overlay(alignment: .bottom) {
                    if showsAttachmentBar {
                        attachmentBar
                            .onGeometryChange(for: CGFloat.self) { [scale = displayScale] in
                                Self.onPixels($0.size.height, scale)
                            } action: { attachmentBarHeight = $0 }
                            // On the keyboard's top while it is up. With it down, the overlay already keeps to the
                            // sheet's safe area, so the bar sits on the home indicator's edge with no padding.
                            .padding(.bottom, keyboardIsUp ? keyboardCover : 0)
                            .background(Theme.background)
                    }
                }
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
                // An attachment or photo added scrolls its preview into view, under however long a message.
                .onChange(of: model.attachments.map(\.id)) { old, new in
                    if let added = new.last(where: { !old.contains($0) }) { showPreview(added) }
                }
                .onChange(of: model.loadingPhotos) { old, new in
                    if let added = new.last(where: { !old.contains($0) }) { showPreview(added) }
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

    /// Everything above the message: the send's status, the recipient rows and the subject, each row with a
    /// separator under it, as the mockup draws them, and no grouped-form insets or cards.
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
            recipients("To", id: ID.to, field: .to, collapsed: model.toIsCollapsed) { copyFieldsControl }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(ID.toRow)
            separator
            suggestions(under: .to)
            if model.isShown(.cc), !model.isUnderSuggestions(.cc) {
                recipients("Cc", id: ID.cc, field: .cc, collapsed: false) { EmptyView() }
                separator
                suggestions(under: .cc)
            }
            if model.isShown(.bcc), !model.isUnderSuggestions(.bcc) {
                recipients("Bcc", id: ID.bcc, field: .bcc, collapsed: false) { EmptyView() }
                separator
                suggestions(under: .bcc)
            }
            if model.isShown(.subject), !model.isUnderSuggestions(.subject) {
                // No label: the placeholder says what it is, and the heavier style sets it apart from the message.
                // It wraps, so a long subject shows whole at the largest text sizes on a narrow phone, where one line
                // clipped it (PILLAR-211); a vertical axis makes it a text view, where Return types a line break
                // rather than submitting, so the line break is taken out again and moves on as Next.
                TextField("Subject", text: $model.subject, prompt: Text("Subject").foregroundStyle(Theme.textSecondary),
                          axis: .vertical)
                    .lineLimit(1...Self.subjectLines)
                    .font(.title3.weight(.semibold))
                    .focused($focus, equals: .subject)
                    .submitLabel(.next)
                    .onSubmit { moveToNextField(from: .subject) }
                    .onChange(of: model.subject) { old, new in
                        guard let input = ComposeModel.subjectInput(old: old, new: new) else { return }
                        model.subject = input.subject
                        if input.isReturn { moveToNextField(from: .subject) }
                    }
                    // Once it holds text, a field's title is no longer its label, and VoiceOver read the subject as an
                    // unnamed text field (PILLAR-211).
                    .accessibilityLabel("Subject")
                    .accessibilityIdentifier(ID.subject)
                    .redactedMail()
                    .padding(.horizontal, margin)
                    .padding(.vertical, rowPadding)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(ID.subjectRow)
                separator
            }
        }
    }

    /// The people matching `field`'s current entry, under its row, while it has the cursor and any match. They show
    /// in place of the rows below it (`ComposeModel.isUnderSuggestions(_:)`), above the keyboard.
    @ViewBuilder private func suggestions(under field: ComposeModel.Field) -> some View {
        if model.suggestionsField == field {
            RecipientSuggestionList(
                suggestions: model.suggestions, margin: margin, offersContacts: model.offersContacts,
                askForContacts: { Task { await model.askForContacts() } }
            ) { model.pick($0) }
        }
    }

    /// The message: left-aligned plain text that takes the rest of the sheet's height, so a tap anywhere under the
    /// text puts the cursor in it. It grows as it is written and scrolls with the rows above it.
    private var message: some View {
        TextField("Message", text: $model.body, selection: $bodySelection, axis: .vertical)
            .focused($focus, equals: .body)
            // As the subject: written in, the message had no label (PILLAR-211).
            .accessibilityLabel("Message")
            .accessibilityIdentifier(ID.body)
            .redactedMail()
            .padding(.horizontal, margin)
            .padding(.vertical, rowPadding)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { messageHeight = $0 }
            .overlay(alignment: .bottom) { marker(ID.messageEnd, "End of message") }
            .overlay(alignment: .topLeading) { caretLine }
            // Down to the bottom inset, not the area's bottom, so a message shorter than what shows doesn't scroll,
            // less the attachments' previews, which sit under it, above the attachment bar.
            .frame(
                maxWidth: .infinity,
                minHeight: max(viewportHeight - bottomInset - fieldsHeight - attachmentsHeight, 0),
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

    /// The scrolling area's bottom inset: what the keyboard or the home indicator covers (`keyboardCover`), and the
    /// attachment bar's height while it shows, so what is scrolled to the bottom is above the bar.
    private var bottomInset: CGFloat {
        keyboardCover + (showsAttachmentBar ? attachmentBarHeight : 0)
    }

    /// As far as the keyboard reaches up over the scrolling area while it is up, and a pixel more, and never less
    /// than the sheet's bottom safe area, which keeps the last line clear of the home indicator. The pixel keeps the
    /// message's end clear of the keyboard's top: scrolled to the inset's edge exactly, it could land a rounding error
    /// under it. The attachment bar sits on this edge.
    private var keyboardCover: CGFloat {
        guard let keyboardTop else { return bottomSafeArea }
        let pixel = displayScale > 0 ? 1 / displayScale : 1
        return max(scrollBottom - keyboardTop + pixel, bottomSafeArea)
    }

    /// Whether the keyboard is up.
    private var keyboardIsUp: Bool { keyboardTop != nil }

    /// The attachment bar shows at the sheet's bottom while the keyboard is down, and above the keyboard while the
    /// message has the cursor. Not while a recipient field or the subject has it: their suggestions need the room.
    private var showsAttachmentBar: Bool {
        !keyboardIsUp || focus == .body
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

    /// The attachments' previews under the message, one each with a thumbnail or its type's icon, its name, its size
    /// or how its download is going, and a remove button, then one for each photo still loading. Nothing while there
    /// are none, so the message takes the whole height.
    @ViewBuilder private var attachmentPreviews: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.attachments.isEmpty || !model.loadingPhotos.isEmpty {
                separator
            }
            ForEach(Array(model.attachments.enumerated()), id: \.element.id) { index, attachment in
                ComposeAttachmentPreview(
                    filename: attachment.filename, mimeType: attachment.mimeType, detail: model.detail(of: attachment),
                    state: model.attachmentStates[attachment.id], thumbnailFile: model.thumbnailFile(of: attachment),
                    accessibilityLabel: model.accessibilityLabel(of: attachment), index: index,
                    canRemove: model.isEditable
                ) {
                    model.removeAttachment(attachment.id)
                }
                .padding(.horizontal, margin)
                .padding(.vertical, 6)
                .id(ID.preview(attachment.id))
            }
            ForEach(Array(model.loadingPhotos.enumerated()), id: \.element) { index, photoID in
                ComposeLoadingPhotoPreview(index: index)
                    .padding(.horizontal, margin)
                    .padding(.vertical, 6)
                    .id(ID.preview(photoID))
            }
        }
    }

    /// Scrolls the preview of the attachment or loading photo `id` to the bottom of what shows.
    private func showPreview(_ id: UUID) {
        scrollPosition.scrollTo(id: ID.preview(id), anchor: .bottom)
    }

    /// The bar at the sheet's bottom: Photos and Files at its leading side, each an icon with its word, as the
    /// mockup's "02 Write" state draws them, and while the keyboard is up, a button at its trailing side that puts it
    /// away. Off while the mail can't change. Attaching puts the keyboard away, so the new preview shows.
    private var attachmentBar: some View {
        VStack(spacing: 0) {
            Divider()
            // At accessibility text sizes the words leave no room on one line: the icons stay, with the words read.
            if dynamicTypeSize.isAccessibilitySize {
                attachmentControls.labelStyle(.iconOnly)
            } else {
                attachmentControls.labelStyle(.titleAndIcon)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(ID.attachmentBar)
    }

    /// The attachment bar's line of controls. At accessibility text sizes its gaps and margins are narrower: at the
    /// largest, with the keyboard up, the icons, the gaps and margins of the default sizes and the fake-data mode's
    /// Attach Test File made a line 413 pt wide in the iPhone Duo's 374 pt sheet, which drew past the sheet's edges
    /// (PILLAR-342; `testFR24SendAndCancelStayWhileTypingAtLargeTextSizes` checks it). Narrower, it is 365 pt. The
    /// words keep to one line and shrink where they must, rather than clip: on the Duo the accessibility audit found
    /// them clipped at the larger sizes it tries, and with no line limit "Photos" broke mid-word at XXXL.
    private var attachmentControls: some View {
        let gap: CGFloat = dynamicTypeSize.isAccessibilitySize ? 12 : 20
        return HStack(spacing: gap) {
            Button {
                focus = nil
                picksPhotos = true
            } label: {
                Label("Photos", systemImage: "photo")
            }
            .disabled(!model.canAttach)
            .accessibilityIdentifier(ID.photos)
            Button {
                focus = nil
                importsFile = true
            } label: {
                Label("Files", systemImage: "paperclip")
            }
            .disabled(!model.canAttach)
            .accessibilityIdentifier(ID.files)
            #if DEBUG
            if AppEnvironment.value(of: AppEnvironment.fakeAuthArgument, in: ProcessInfo.processInfo.arguments)
                != nil {
                // Debug builds in the fake-data mode only, for UI tests and captures, which can't drive the
                // system pickers.
                Button {
                    focus = nil
                    model.attachTestFile()
                } label: {
                    Label("Attach Test File", systemImage: "hammer")
                        .labelStyle(.iconOnly)
                }
                .disabled(!model.canAttach)
                .accessibilityIdentifier(ID.attachTestFile)
            }
            #endif
            Spacer(minLength: 0)
            if keyboardIsUp {
                Button {
                    focus = nil
                } label: {
                    Label("Hide Keyboard", systemImage: "keyboard.chevron.compact.down")
                        .labelStyle(.iconOnly)
                }
                .accessibilityIdentifier(ID.dismissKeyboard)
            }
        }
        .buttonStyle(.borderless)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, gap)
        .padding(.vertical, 10)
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

    /// Cancel, the sending address and Send, in a bar that never scrolls. The address takes whatever room Cancel and
    /// Send leave, and truncates in the middle, so a long one never pushes them off the bar. When
    /// that room can't show `readableAddressWidth` of it, as at accessibility text sizes, where the buttons alone
    /// take most of the bar, the address moves to a line of its own under them, so the reader can still tell which
    /// address the mail goes from without opening the menu (PILLAR-213).
    private var header: some View {
        ViewThatFits(in: .horizontal) {
            // The whole address fits beside the buttons.
            barOnOneLine(addressWidth: nil)
            // Enough of the address to read, its start and its domain's end, fits beside them.
            barOnOneLine(addressWidth: readableAddressWidth)
            // Neither fits: Cancel and Send on one line, the address on the next, across the bar.
            VStack(spacing: 8) {
                HStack {
                    // At the largest sizes the buttons can be wider than the bar: Cancel's label shrinks a little
                    // instead, so the row keeps its margins and a gap before Send.
                    leadingButton.lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 8)
                    trailingButton.fixedSize()
                }
                fromControl
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    /// The bar on one line, with the address between Cancel and Send. `addressWidth` is the least room the address
    /// needs there, and nil asks for room for all of it: `ViewThatFits` takes this line only when that room is left.
    private func barOnOneLine(addressWidth: CGFloat?) -> some View {
        HStack {
            leadingButton.fixedSize()
            fromControl
                .frame(minWidth: addressWidth, idealWidth: addressWidth, maxWidth: .infinity)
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
            if model.kind == .forward {
                // The field's row first, then the cursor: a kept forward's To, with its recipients, opens as its
                // summary, which has no field to focus, and a focus set before the field is in place is lost
                // (PILLAR-211). Only a forward: a new mail a `mailto:` link fills opens with To as its summary and
                // no cursor, as testAMailtoLinkOpensComposeFilledIn checks.
                model.focusMoved(to: field)
                await Task.yield()
            }
            focus = field
            guard field == .body else { return }
            await Task.yield()
            bodySelection = TextSelection(insertionPoint: model.body.startIndex)
        }
    }

    /// The Next key: the cursor moves on to the next field the sheet shows, with what was typed left in place.
    private func moveToNextField(from field: ComposeModel.Field) {
        let (next, rowComes) = model.moveToNextField(from: field)
        guard rowComes else {
            focus = next
            return
        }
        // The row was under the suggestion list, which is gone now: the row is there for the cursor on the next
        // turn, as a focus set before the row is in place is lost.
        Task {
            await Task.yield()
            focus = next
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

    /// A recipient row: its name, the field's chips and entry (`RecipientChipField`), and `trailing` at its end,
    /// with a line under the field naming any entry that isn't an address. At accessibility text sizes the name and
    /// `trailing` sit on a line above the field.
    private func recipients(
        _ label: String, id: String, field: ComposeModel.Field, collapsed: Bool,
        @ViewBuilder trailing: () -> some View
    ) -> some View {
        // The field's name stays once it has text. VoiceOver reads it as the field's label.
        let name = Text(label)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityHidden(true)
        // The entry wraps (a vertical axis), so it is a text view, where Return would type a line break rather than
        // submit: `RecipientKeys` makes Return move on as Next does in the other fields, keeps a pasted list's
        // addresses apart, and hears a Backspace in the empty entry, which selects and then removes the last chip.
        let entry = TextField(
            label, text: Binding(get: { model.list(field).entry }, set: { model.setEntry(field, $0) }),
            prompt: Text(""), axis: .vertical)
            .keyboardType(.emailAddress)
            .textContentType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .submitLabel(.next)
            .onSubmit { moveToNextField(from: field) }
            .background {
                RecipientKeys(isActive: focus == field) {
                    moveToNextField(from: field)
                } onBackspaceInEmpty: {
                    model.backspaceInEmptyEntry(field)
                } onSeparated: { text in
                    model.setEntry(field, text)
                    return model.list(field).entry
                } onPasted: { text in
                    model.setEntry(field, text, pasted: true)
                    return model.list(field).entry
                }
            }
            // A field on a vertical axis is a text view, which doesn't take the field's title as its label: without
            // this VoiceOver read the entry as an unnamed text field (PILLAR-211).
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
            .redactedMail()
        let input = RecipientChipField(model: model, field: field, name: label) { chip in
            model.tapChip(field, chip)
            focus = field
        } entry: {
            entry
        }
        // While To isn't edited it is one line: the first recipient and the count of the others, then a chevron. A tap
        // anywhere on it expands To and puts the cursor there. VoiceOver reads "To", every address, and a button.
        // The row's name is inside the button, before the recipient or (`nameAbove`, at accessibility sizes) on a
        // line above it, so the element that reads "To" covers the drawn "To". Beside it, hidden, the accessibility
        // audit found the name drawn outside every element and reported it as "Potentially inaccessible text" with
        // no element (PILLAR-301). The button is mail in a report, name and all.
        func summary(nameAbove: Bool) -> some View {
            Button {
                model.expandTo()
                // On the next turn, once the field is in place: a focus set before it exists is lost.
                Task {
                    await Task.yield()
                    focus = field
                }
            } label: {
                // The chevron follows the recipient, as in the mockup; the spacer after it keeps the whole row the
                // tap target.
                VStack(alignment: .leading, spacing: 4) {
                    if nameAbove { name }
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        if !nameAbove {
                            name.frame(width: labelWidth, alignment: .leading)
                                .padding(.trailing, 8)
                        }
                        HStack(spacing: 6) {
                            Text(model.toSummary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer(minLength: 0)
                        }
                    }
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
        }
        return VStack(alignment: .leading, spacing: 4) {
            if dynamicTypeSize.isAccessibilitySize {
                // At accessibility sizes the name's column and the Cc/Bcc control leave the field no room on one
                // line, and at the largest they were wider than the sheet, which pushed everything in it, the bar
                // too, past the sheet's edges. The name and the control go on a line above the field instead.
                if collapsed {
                    // The control over the end of the name's line, inside the button's frame, and read after it.
                    summary(nameAbove: true).overlay(alignment: .topTrailing) { trailing() }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        name
                        Spacer(minLength: 8)
                        trailing()
                    }
                    input
                }
            } else {
                // The row's control after its field and chips, whose wrapped lines VoiceOver otherwise read after
                // it, as it sits on their first line (PILLAR-211).
                HStack(alignment: .firstTextBaseline) {
                    if collapsed {
                        summary(nameAbove: false)
                    } else {
                        name.frame(width: labelWidth, alignment: .leading)
                        input
                    }
                    trailing()
                        .accessibilitySortPriority(-1)
                }
                .accessibilityElement(children: .contain)
            }
            // Without the entry being typed while the suggestions show under the field: it isn't an address yet.
            let invalid = model.invalidRecipientsShown(field)
            if !invalid.isEmpty {
                Text("Not an address: " + invalid.joined(separator: ", "))
                    .font(.footnote)
                    .foregroundStyle(Theme.error)
                    .accessibilityIdentifier(ID.invalid(label.lowercased()))
                    .redactedMail()
            }
            // An address the mail already had (PILLAR-209): said in the secondary style, as it isn't an error, and
            // announced to VoiceOver once, when it comes.
            if let notice = model.notice, notice.field == field {
                Text(notice.text)
                    .font(.footnote)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier(ID.notice(label.lowercased()))
                    .redactedMail()
            }
        }
        .padding(.horizontal, margin)
        .padding(.vertical, rowPadding)
        .onChange(of: model.notice) { _, notice in
            if let notice, notice.field == field { AccessibilityNotification.Announcement(notice.text).post() }
        }
    }
}
