import HermesAPI
import HermesChat
import PhotosUI
import SwiftUI

/// A conversation: a session stored on the Hermes instance. Shows its messages, with the floating composer
/// over their bottom; a message, with its photos, streams the reply in from the instance.
/// A session created outside the app is forked on the first message, see `RemoteTranscript`.
struct ChatView: View {
    let transcript: RemoteTranscript

    @State private var draft = ""
    @State private var isAddingImages = false
    /// The photos picked in the add sheet. `pending` follows it.
    @State private var pickerItems: [PhotosPickerItem] = []
    /// Ids of the photos taken with the camera, in the order taken. They are not part of the picker selection.
    @State private var cameraIDs: [String] = []
    @State private var pending = PendingAttachments<String>()
    /// Where the transcript is scrolled. While the reader scrolls it holds the id of the line at the top of
    /// the viewport; set it to scroll there, or to the end.
    @State private var position = ScrollPosition(idType: String.self)
    /// Further tries left for a scroll to the end, checked when the scroll stops: lines not laid out yet
    /// have estimated heights, so the first scroll can stop short.
    @State private var endRetries = 0
    /// Set when the reader stops on the oldest shown line; cleared once the older page is in place.
    @State private var loadingOlder = false
    @FocusState private var isComposerFocused: Bool
    /// `false` while the reader is scrolled away from the newest line: shows the scroll-to-bottom button.
    @State private var isAtBottom = true
    /// The transcript's last reported scroll geometry, `nil` until it is laid out.
    @State private var metrics: ScrollMetrics?
    /// Set while the transcript scrolls to follow its end (the keyboard opened): the scroll-to-bottom button
    /// stays hidden until the scroll stops.
    @State private var isFollowingEnd = false
    /// The transcript's scroll phase: whether the reader's finger, or the glide after a flick, moves it.
    @State private var scrollPhase = ScrollPhase.idle
    /// Where the reader's drag started, while the keyboard is open: dragging towards older lines from
    /// there hides it, as in Messages.
    @State private var dragStartOffset: Double?
    /// Stops the transcript's glide after a flick, so the scroll-to-bottom button acts at once.
    @State private var glide = ScrollGlide()

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.voiceService) private var voice
    /// What the draft held when the dictation began: the dictated text is added to it.
    @State private var draftBeforeDictation = ""

    /// Id of the invisible line under the last message, padding included: the end of the content.
    private static let endID = "transcript-end"

    var body: some View {
        VStack(spacing: 0) {
            statusView

            // `defaultScrollAnchor(.bottom)` and `ScrollViewProxy.scrollTo` are not used: with a lazy stack on
            // iOS 27 the first leaves the viewport blank until the user scrolls, and the second does nothing
            // after a prepend. The scroll position is driven through `scrollPosition(_:anchor:)` instead.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(transcript.lines) { line in
                        Group {
                            if let notice = line.notice {
                                if line.isDeliveredRun {
                                    // The agent's reply right below gives the Run's result: nothing to unfold.
                                    NoticeRow(label: notice, details: "", systemImage: "bell")
                                } else {
                                    NoticeRow(label: notice, details: line.text)
                                }
                            } else {
                                MessageRow(
                                    line: line, storedImages: transcript.storedImages,
                                    onAnswerApproval: { requestID, choice in
                                        Task { await transcript.answerApproval(requestID, choice: choice) }
                                    }
                                )
                            }
                        }
                        // Side padding and column width on each row, not on the stack: every row then spans the
                        // scroll view from its leading edge. When the content above changes height, the scroll
                        // view keeps the row it tracks in place by its top-leading corner, which moved the
                        // whole transcript sideways by the padding while rows started inset.
                        .padding(.horizontal)
                        .readableWidth()
                    }
                }
                .scrollTargetLayout()
                .padding(.vertical)

                // Outside the lazy stack, so it is always laid out, and full width, so a scroll to it never
                // moves the lines sideways.
                Color.clear
                    .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                    .id(Self.endID)
                    .background(ScrollGlideAnchor(glide: glide))
            }
            // Before the inset, so a tap on the composer does not hide the keyboard.
            .dismissesKeyboard($isComposerFocused)
            .scrollPosition($position, anchor: .top)
            // One source for where the reader stands. The container is the part between the navigation bar
            // and the composer (and keyboard), so the keyboard opening shows here as a shorter container.
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                ScrollMetrics(
                    contentHeight: geometry.contentSize.height,
                    offset: geometry.contentOffset.y,
                    containerHeight: geometry.containerSize.height,
                    topInset: geometry.contentInsets.top,
                    bottomInset: geometry.contentInsets.bottom
                )
            } action: { old, new in
                metrics = new
                // Dragging back towards older lines hides the keyboard.
                if let start = dragStartOffset, ScrollEdge.isDraggingBack(from: start, to: new.offset) {
                    dragStartOffset = nil
                    isComposerFocused = false
                }
                // The keyboard opened or closed, the composer grew, or the content stopped fitting while the
                // reader was at the end: keep the newest line just above the composer, and never leave the
                // content scrolled past its end. Not while the reader's finger or a glide moves the transcript:
                // the scroll view settles back within its bounds by itself when they stop.
                let isReaderScrolling = scrollPhase == .interacting || scrollPhase == .decelerating
                // Growth follows the end only while something arrives: a block the reader unfolds stays put.
                let followsGrowth = transcript.isSending || endRetries > 0
                switch isReaderScrolling ? .none : ScrollEdge.follow(from: old, to: new, followsGrowth: followsGrowth) {
                case .end:
                    isFollowingEnd = true
                    scrollToEnd(animation: .smooth(duration: 0.25))
                case .top:
                    withAnimation(.smooth(duration: 0.25)) {
                        position.scrollTo(edge: .top)
                    }
                case .none:
                    break
                }
                if new.isNearBottom {
                    isFollowingEnd = false
                }
                // Content that fits shows the same whether held by its top or its bottom edge. Held by the
                // bottom, a block the reader unfolds would push the lines above it up, the tapped header with
                // them: hold it by the top. A reply that makes it stop fitting follows the end as before.
                if new.fitsInView, position.edge == .bottom, !isReaderScrolling {
                    position.scrollTo(edge: .top)
                }
                updateIsAtBottom()
            }
            .onScrollPhaseChange { _, phase in
                scrollPhase = phase
                dragStartOffset = phase == .interacting && isComposerFocused ? metrics?.offset : nil
                switch phase {
                case .interacting:
                    // The reader took over: a scroll to the end under way is not finished.
                    endRetries = 0
                    isFollowingEnd = false
                    updateIsAtBottom()
                case .idle:
                    if isFollowingEnd {
                        isFollowingEnd = false
                        updateIsAtBottom()
                    }
                    // A scroll to the end that stopped short goes on from there.
                    if endRetries > 0 {
                        if isAtBottom {
                            endRetries = 0
                        } else {
                            endRetries -= 1
                            scrollToEnd(animation: .smooth(duration: 0.2))
                        }
                    }
                    // Stopping on the oldest shown line pulls in the next older page.
                    if !loadingOlder, transcript.hasMore, transcript.state == .loaded,
                       let topID = position.viewID(type: String.self), topID == transcript.lines.first?.id
                    {
                        loadingOlder = true
                    }
                default:
                    break
                }
            }
            .task(id: loadingOlder) {
                guard loadingOlder else { return }
                let firstShown = position.viewID(type: String.self)
                await transcript.loadMore()
                // Older lines went above: put the line the reader was on back at the top.
                if let firstShown {
                    position.scrollTo(id: firstShown, anchor: .top)
                }
                loadingOlder = false
            }
            // A message sent from here scrolls the transcript to its end.
            .onChange(of: transcript.lines.last?.id) { oldID, lastID in
                if oldID != nil, lastID != nil {
                    endRetries = 2
                    scrollToEnd(animation: .default)
                }
            }
            // A step or delta of the reply being streamed makes its line taller. The lazy stack can stop drawing
            // its rows when a line grows under a scroll to the end, leaving the viewport blank: the scroll is
            // asked again, which also keeps the newest step or delta in view while the reader follows the end.
            .onChange(of: transcript.lines.last?.steps.count) { _, _ in
                if transcript.isSending, isAtBottom || endRetries > 0 {
                    endRetries = max(endRetries, 1)
                    scrollToEnd(animation: nil)
                }
            }
            .onChange(of: transcript.lines.last?.text) { _, _ in
                if transcript.isSending, isAtBottom || endRetries > 0 {
                    endRetries = max(endRetries, 1)
                    scrollToEnd(animation: nil)
                }
            }
            // An approval card makes the reply taller as well.
            .onChange(of: transcript.lines.last?.approvals.count) { _, _ in
                if transcript.isSending, isAtBottom || endRetries > 0 {
                    endRetries = max(endRetries, 1)
                    scrollToEnd(animation: nil)
                }
            }
            // The lines scroll beneath the composer.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerArea
            }
        }
        .navigationTitle(transcript.title ?? ConversationTitle.placeholder)
        .inlineNavigationTitle()
        .sheet(isPresented: $isAddingImages) {
            AddToMessageSheet(
                selection: $pickerItems,
                maxSelectionCount: max(1, RemoteTranscript.maxImagesPerMessage - cameraIDs.count),
                canAddPhoto: pending.entries.count < RemoteTranscript.maxImagesPerMessage,
                onPhotoTaken: addCameraPhoto
            )
        }
        .onChange(of: pickerItems) { _, items in
            loadPicked(items)
        }
        // The browser starts the load when the session opens; this waits for it, or loads again if it was
        // never started. On iOS 27 a collapsed split view can skip or cancel this task, so the jump to the
        // newest line also runs when the first load lands.
        // A conversation opened with the start of a request (a new Scheduled Task): the user completes it.
        .onAppear {
            if draft.isEmpty, let suggested = transcript.takeSuggestedDraft() {
                draft = suggested
                isComposerFocused = true
            }
        }
        .task(id: transcript.sessionID) {
            if transcript.state != .loaded {
                await transcript.load()
            }
            await scrollToNewest()
        }
        // Back in the foreground: catch up with a turn that ran or started while the app was away. A reply whose
        // stream iOS dropped in the background recovers by itself, see `RemoteTranscript`.
        .onChange(of: scenePhase) { oldPhase, newPhase in
            StreamDiagnostics.log(
                "scenePhase \(oldPhase) -> \(newPhase), transcript \(transcript.activeSessionID) "
                    + "(state: \(transcript.state), sending: \(transcript.isSending), "
                    + "error: \(transcript.sendError != nil))"
            )
            if newPhase == .active {
                Task { await transcript.resumeAfterForeground() }
            }
        }
        .onChange(of: transcript.state) { oldState, newState in
            if oldState == .loading, newState == .loaded, position.viewID == nil, position.edge == nil {
                Task { await scrollToNewest() }
            }
        }
    }
}

private extension ChatView {
    var composerArea: some View {
        VStack(spacing: 8) {
            // A session created elsewhere (web dashboard, TUI) is forked on the first message.
            if !transcript.acceptsMessages {
                ComposerStatus {
                    Text("Started outside the app. Your next message continues it as a new conversation.")
                        .foregroundStyle(.secondary)
                }
            }

            if let error = transcript.sendError {
                ComposerStatus {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }

            // Sending while an approval waits stops the turn first: say so before the user does it.
            if hasPendingApproval {
                ComposerStatus {
                    Text("Sending a message will stop the agent's turn")
                        .foregroundStyle(.secondary)
                }
            }

            if let failure = voice?.failure {
                DictationNotice(error: failure) { voice?.tapMicrophone() }
            }

            ChatComposer(
                draft: $draft,
                isFocused: $isComposerFocused,
                pendingImages: pending.attachments,
                onRemoveImage: removeImage,
                onAdd: { isAddingImages = true },
                canSend: canSend,
                onSend: send,
                dictation: voice?.phase,
                onDictationTap: { voice?.tapMicrophone() }
            )
        }
        .readableWidth()
        // The dictated text goes into the draft, after what was already typed.
        .onChange(of: voice?.session.state == .listening) { _, isListening in
            if isListening { draftBeforeDictation = draft }
        }
        .onChange(of: voice?.session.text) { _, text in
            guard let voice, voice.session.state == .listening, let text else { return }
            draft = Self.joined(draftBeforeDictation, text)
        }
        // One microphone: leaving the conversation ends the dictation.
        .onDisappear {
            voice?.session.cancel()
            voice?.session.dismissFailure()
        }
        .scrollToBottomButton(isVisible: !isAtBottom) {
            endRetries = 2
            // SwiftUI ignores a scroll asked for while the transcript still glides after a flick: the glide
            // is stopped, and the scroll to the end goes on as soon as it is idle (see `endRetries`).
            if scrollPhase == .decelerating {
                glide.stop()
            }
            scrollToEnd(animation: .smooth(duration: 0.35))
        }
    }

    var canSend: Bool {
        !pending.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `true` while an approval of the conversation waits for an answer (pending, being sent, or failed): a
    /// message sent now interrupts the turn (see `RemoteTranscript.send`).
    var hasPendingApproval: Bool {
        transcript.lines.contains { line in line.approvals.contains { !$0.isResolved } }
    }

    /// `base` followed by `dictated`, with a space between when `base` does not end with whitespace.
    static func joined(_ base: String, _ dictated: String) -> String {
        guard !base.isEmpty, !dictated.isEmpty else { return base + dictated }
        return base.last?.isWhitespace == true ? base + dictated : base + " " + dictated
    }

    func send() {
        // A dictation still running ends here, and its text goes with the message.
        voice?.session.cancel()
        voice?.session.clearText()
        let text = draft
        let images = pending.attachments
        draft = ""
        pending.clear()
        pickerItems = []
        cameraIDs = []
        Task { await transcript.send(text, images: images) }
    }

    /// Everything the composer should hold: the picked photos, then the camera photos.
    func selectedIDs(_ items: [PhotosPickerItem]) -> [String] {
        // The shared photo library gives every item an identifier.
        items.compactMap(\.itemIdentifier) + cameraIDs
    }

    /// Loads the newly picked photos into the composer and drops the deselected ones.
    func loadPicked(_ items: [PhotosPickerItem]) {
        // Camera photos count against the limit too: trim the picks that do not fit.
        let room = RemoteTranscript.maxImagesPerMessage - cameraIDs.count
        if items.count > room {
            pickerItems = Array(items.prefix(max(0, room)))
            return
        }
        let toLoad = pending.select(selectedIDs(items))
        for item in items {
            guard let id = item.itemIdentifier, toLoad.contains(id) else { continue }
            Task {
                let attachment = await ImageAttachmentLoader.attachment(from: item)
                pending.finishLoading(id, attachment: attachment)
            }
        }
    }

    /// Adds a photo taken with the camera, downscaled like a picked one.
    func addCameraPhoto(_ data: Data) {
        guard pending.entries.count < RemoteTranscript.maxImagesPerMessage,
              let attachment = ImageAttachmentLoader.jpegAttachment(from: data)
        else { return }
        let id = "camera-\(UUID().uuidString)"
        cameraIDs.append(id)
        _ = pending.select(selectedIDs(pickerItems))
        pending.finishLoading(id, attachment: attachment)
    }

    func removeImage(at index: Int) {
        let id = pending.entries[index].id
        cameraIDs.removeAll { $0 == id }
        let remaining = Set(pending.remove(id))
        pickerItems.removeAll { $0.itemIdentifier.map { !remaining.contains($0) } ?? true }
    }

    /// Scrolls to the end of the transcript in one move, so it can be animated: the bottom of the newest
    /// line, with the padding under it, comes just above the composer, however tall the line is.
    ///
    /// Setting the position to the value it already holds does nothing. After a scroll to the bottom edge
    /// that the reader has not moved from, the end marker under the last line is asked for instead.
    ///
    /// Content that fits in the visible part is left where it is: there is nothing to scroll, and a scroll
    /// to a line or an edge then moves the content out of its bounds, on both axes, where it stays (lines
    /// shifted sideways or down, or not drawn at all). If the content outgrows the screen afterwards, the
    /// geometry change scrolls it.
    func scrollToEnd(animation: Animation?) {
        guard !transcript.lines.isEmpty, metrics?.fitsInView != true else { return }
        var target = position
        if target.edge == .bottom {
            target.scrollTo(id: Self.endID, anchor: .bottom)
        } else {
            target.scrollTo(edge: .bottom)
        }
        withAnimation(animation) {
            position = target
        }
    }

    /// Opens the transcript on its newest line. The lazy stack estimates the height of rows it has not
    /// laid out yet, so the first jump can stop short: the end is asked for twice more, each time with a
    /// different value so the position changes.
    ///
    /// A conversation shorter than the screen stops after the scroll to the bottom edge, which keeps the
    /// content in its bounds: asking for the end marker there would push the lines down, out of the scroll
    /// view's bounds.
    func scrollToNewest() async {
        guard let lastID = transcript.lines.last?.id else { return }
        position.scrollTo(id: lastID, anchor: .top)
        try? await Task.sleep(for: .milliseconds(10))
        position.scrollTo(edge: .bottom)
        try? await Task.sleep(for: .milliseconds(10))
        if metrics?.fitsInView != true {
            position.scrollTo(id: Self.endID, anchor: .bottom)
        }
    }

    /// Shows the scroll-to-bottom button when the end of the transcript is out of view, except while the
    /// transcript is scrolling to follow it.
    func updateIsAtBottom() {
        let atBottom = isFollowingEnd || (metrics?.isNearBottom ?? true)
        guard atBottom != isAtBottom else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            isAtBottom = atBottom
        }
    }

    /// Loading, streaming and failure state, above the transcript.
    @ViewBuilder
    var statusView: some View {
        if transcript.isSending {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Streaming reply…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
        }

        switch transcript.state {
        case .idle, .loaded:
            EmptyView()
        case .loading:
            ProgressView()
                .padding(.vertical, 8)
        case .failed(let error):
            VStack(alignment: .leading, spacing: 4) {
                Text(error.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    Task {
                        await transcript.load()
                        await scrollToNewest()
                    }
                }
            }
            .padding()
        }
    }
}

extension View {
    /// Keeps the transcript and the composer in a centered column no wider than `ChatLayout.readableWidth`,
    /// as the Claude app does: on a wide Mac window or an iPad, lines stay short enough to read. Narrower
    /// screens, such as an iPhone, are not affected.
    func readableWidth() -> some View {
        frame(maxWidth: ChatLayout.readableWidth)
            .frame(maxWidth: .infinity)
    }
}

enum ChatLayout {
    /// Widest the conversation column gets, its side padding included.
    static let readableWidth: CGFloat = 760
}

/// One message of a conversation. A reply is laid out straight on the page, full width, without a
/// background; a message from the user sits in a rounded bubble on the right, with its images above it.
struct MessageRow: View {
    let line: TranscriptLine
    /// Loads the images a stored message names, `nil` without a sidecar.
    var storedImages: StoredImageLoader?
    /// Answers the approval `requestID` with a choice. Only the cards of a reply that has approvals use it.
    var onAnswerApproval: ((String, ApprovalChoice) -> Void)?

    private var isUser: Bool { line.role == "user" }

    var body: some View {
        if isUser {
            VStack(alignment: .trailing, spacing: 6) {
                images
                if !line.text.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(preview ?? line.text)
                            .textSelection(.enabled)
                        if preview != nil {
                            FullTextButton(text: line.text)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(.primary.opacity(0.12), in: .rect(cornerRadius: 22, style: .continuous))
                }
                if line.isQueued {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text("Queued")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                }
            }
            .padding(.leading, 40)
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                // The tools the agent ran: a line of their own, or above the text of a reply being streamed.
                if !line.steps.isEmpty {
                    ActivityView(steps: line.steps)
                        .padding(.bottom, line.text.isEmpty ? 0 : 18)
                }
                // Where the tool is blocked: one card per approval, answered separately.
                ForEach(line.approvals) { entry in
                    ApprovalCardView(entry: entry) { choice in
                        onAnswerApproval?(entry.id, choice)
                    }
                    .padding(.bottom, line.text.isEmpty ? 0 : 12)
                }
                images
                MarkdownView(source: preview ?? line.text)
                if preview != nil {
                    FullTextButton(text: line.text)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The start of a message too long to draw whole, such as a pasted log or JSON page, or `nil`.
    private var preview: String? {
        LongText.preview(of: line.text)
    }

    @ViewBuilder
    private var images: some View {
        if !line.images.isEmpty {
            MessageImages(
                images: line.images,
                loader: storedImages,
                alignment: isUser ? .trailing : .leading
            )
        }
    }
}

/// A line the instance wrote in the user's place, such as the results of a background task handed to the
/// agent: a short label rather than a user message. A tap shows the full text.
struct NoticeRow: View {
    let label: String
    let details: String
    var systemImage = "arrow.triangle.branch"

    @State private var isExpanded = false

    var body: some View {
        if details.isEmpty {
            Label(label, systemImage: systemImage)
                .lineLimit(1)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .labelStyle(NoticeLabelStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            expandable
        }
    }

    private var expandable: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                // Not animated: see `ActivityView`. Only the chevron turns.
                isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: systemImage)
                    Text(label)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(.snappy, value: isExpanded)
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(isExpanded ? "Hides the details" : "Shows the details")

            if isExpanded, !details.isEmpty {
                let preview = LongText.preview(of: details)
                VStack(alignment: .leading, spacing: 10) {
                    MarkdownView(source: preview ?? details)
                    if preview != nil {
                        FullTextButton(text: details)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Icon and title six points apart, as in the expandable notice.
private struct NoticeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon
            configuration.title
        }
    }
}
