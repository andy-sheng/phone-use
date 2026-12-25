import AppKit
import PhoneUseKit
import SwiftUI
import UniformTypeIdentifiers

/// Where the content for the device clipboard is written, pasted and checked before it is sent.
struct ClipboardComposer: View {
    @ObservedObject var model: DeviceClipboardModel
    /// Android takes only text.
    let takesImages: Bool
    let send: () -> Void

    @State private var choosesImages = false
    @State private var isFocused = false
    @State private var isContainerDropTargeted = false
    @State private var isEditorDropTargeted = false
    @State private var isHoveringClear = false

    private var isEmpty: Bool { model.draft.contents(takesImages: takesImages).items.isEmpty }
    private var hasDraftContent: Bool { !model.draft.text.isEmpty || !model.draft.pictures.isEmpty }
    private var isDropTargeted: Bool { isContainerDropTargeted || isEditorDropTargeted }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = model.notice {
                ClipboardNoticeBanner(text: notice.text, isError: notice.isError) {
                    model.dismissNotice()
                }
            } else if !takesImages, !model.draft.pictures.isEmpty {
                ClipboardNoticeBanner(text: L("Android takes only text. Images are not sent."), isError: false)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(L("Send to Device"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if hasDraftContent {
                    Button { model.clearDraft() } label: {
                        Text(L("Clear"))
                            .font(.caption)
                            .foregroundStyle(isHoveringClear ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringClear = $0 }
                    .disabled(model.isSending)
                } else {
                    Text(L("Replaces the device clipboard"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            composerCard
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .fileImporter(isPresented: $choosesImages, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let files) = result else { return }
            Task { await model.add(MacClipboard(files: files), takesImages: takesImages) }
        }
    }

    private var composerCard: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            if !model.draft.pictures.isEmpty {
                pictures
            }
            ClipboardTextEditor(
                text: $model.draft.text,
                placeholder: takesImages ? L("Type, paste, or drop text and images") : L("Type or paste text here"),
                isFocused: $isFocused,
                isDropTargeted: $isEditorDropTargeted
            ) { copied in
                Task { await model.add(copied, takesImages: takesImages) }
            }
            actionBar
        }
        .padding(10)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: shape)
        .overlay {
            if isDropTargeted {
                shape.fill(Color.accentColor.opacity(0.08))
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: borderWidth)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .center) {
            if isDropTargeted && takesImages {
                Label(L("Drop images to add"), systemImage: "photo.badge.plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.92), in: Capsule())
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeInOut(duration: 0.14), value: isFocused)
        .animation(.easeInOut(duration: 0.14), value: isDropTargeted)
        .onDrop(of: [.fileURL, .image], isTargeted: $isContainerDropTargeted) { providers in
            handleDrop(providers)
        }
        .disabled(model.isSending)
    }

    private var borderColor: Color {
        if isDropTargeted { return .accentColor }
        if isFocused { return .accentColor.opacity(0.8) }
        return .primary.opacity(0.14)
    }

    private var borderWidth: CGFloat {
        if isDropTargeted { return 1.75 }
        if isFocused { return 1.5 }
        return 1
    }

    private var actionBar: some View {
        HStack(spacing: 6) {
            ClipboardComposerPill(
                title: L("From Mac"),
                help: L("Paste from This Mac"),
                systemImage: "doc.on.clipboard"
            ) {
                Task { await model.paste(takesImages: takesImages) }
            }
            if takesImages {
                ClipboardComposerPill(
                    title: L("Images"),
                    help: L("Add Images…"),
                    systemImage: "photo.badge.plus"
                ) {
                    choosesImages = true
                }
            }
            Spacer(minLength: 4)
            ClipboardSendButton(
                isSending: model.isSending,
                isEmpty: isEmpty,
                action: send
            )
        }
    }

    private func mayHaveAlpha(_ image: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    private var pictures: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(model.draft.pictures) { picture in
                    ZStack {
                        if let preview = picture.preview {
                            let hasAlpha = mayHaveAlpha(preview)
                            if hasAlpha {
                                CheckerboardBackground(squareSize: 6)
                                Image(preview, scale: 1, label: Text(L("Image")))
                                    .resizable()
                                    .scaledToFit()
                                    .padding(4)
                            } else {
                                Image(preview, scale: 1, label: Text(L("Image")))
                                    .resizable()
                                    .scaledToFill()
                            }
                        } else {
                            Color.primary.opacity(0.06)
                            Image(systemName: "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 58, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
                    )
                    .opacity(takesImages ? 1 : 0.45)
                    .help(picture.image.summary)
                    .overlay(alignment: .topTrailing) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                model.draft.pictures.removeAll { $0.id == picture.id }
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.68))
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                        .help(L("Remove Image"))
                        .accessibilityLabel(L("Remove Image"))
                    }
                }
            }
        }
        .scrollIndicators(.never)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let relevant = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        }
        guard !relevant.isEmpty else { return false }
        Task {
            var files: [URL] = []
            var imageData: [Data] = []
            for provider in relevant {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                   let url = await Self.loadFileURL(from: provider) {
                    if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
                        files.append(url)
                    }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier),
                          let data = await Self.loadImageData(from: provider) {
                    imageData.append(data)
                }
            }
            let dropped = MacClipboard(files: files, imageData: imageData)
            guard dropped.hasImages else { return }
            await model.add(dropped, takesImages: takesImages)
        }
        return true
    }

    private nonisolated static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private nonisolated static func loadImageData(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

/// Subtle pill button in the composer's bottom bar, with clear icon + label affordance.
private struct ClipboardComposerPill: View {
    let title: String
    let help: String
    let systemImage: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(isHovered && isEnabled ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                .primary.opacity(isHovered && isEnabled ? 0.11 : 0.055),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Prominent Send capsule button, matched to the exact height and geometry of the composer pills.
private struct ClipboardSendButton: View {
    let isSending: Bool
    let isEmpty: Bool
    let action: () -> Void

    @State private var isHovered = false

    private var isProminent: Bool { !isEmpty || isSending }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isSending {
                    ProgressView()
                        .controlSize(.mini)
                        .environment(\.colorScheme, .dark)
                } else {
                    Text(L("Send"))
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10, weight: .bold))
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(isProminent ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 10)
            .frame(minWidth: 58, minHeight: 24)
            .frame(height: 24)
            .background(backgroundStyle, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    isProminent ? Color.white.opacity(0.18) : Color.clear,
                    lineWidth: 0.5
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .keyboardShortcut(.return, modifiers: .command)
        .help(L("Send (⌘Return)"))
        .disabled(isEmpty || isSending)
    }

    private var backgroundStyle: AnyShapeStyle {
        guard isProminent else { return AnyShapeStyle(.primary.opacity(0.08)) }
        return AnyShapeStyle(Color.accentColor.opacity(isHovered && !isSending ? 0.88 : 1.0))
    }
}

/// A plain text field of several lines that leaves the text exactly as typed, without smart quotes,
/// and passes on the images that are pasted or dropped into it.
struct ClipboardTextEditor: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var isFocused: Binding<Bool> = .constant(false)
    var isDropTargeted: Binding<Bool> = .constant(false)
    let receiveImages: (MacClipboard) -> Void
    private static let heights: ClosedRange<CGFloat> = 44...160

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let editor = TextView.make()
        editor.delegate = context.coordinator
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = scroll.documentView as? TextView else { return }
        editor.receiveImages = receiveImages
        editor.onFocusChange = { [weak coordinator = context.coordinator] focused in
            Task { @MainActor in coordinator?.parent.isFocused.wrappedValue = focused }
        }
        editor.onDropTargetChange = { [weak coordinator = context.coordinator] targeted in
            Task { @MainActor in coordinator?.parent.isDropTargeted.wrappedValue = targeted }
        }
        editor.placeholder = placeholder
        editor.isEditable = context.environment.isEnabled
        // An input method that is composing keeps its marked text.
        if editor.string != text, !editor.hasMarkedText() { editor.string = text }
    }

    /// Grows with the text up to a limit, then scrolls.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let editor = nsView.documentView as? TextView else { return nil }
        return CGSize(width: width, height: min(max(editor.height(width: width), Self.heights.lowerBound), Self.heights.upperBound))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ClipboardTextEditor
        init(_ parent: ClipboardTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.text = editor.string
        }
    }

    final class TextView: NSTextView {
        var receiveImages: ((MacClipboard) -> Void)?
        var onFocusChange: ((Bool) -> Void)?
        var onDropTargetChange: ((Bool) -> Void)?
        var placeholder = "" {
            didSet {
                guard placeholder != oldValue else { return }
                setAccessibilityPlaceholderValue(placeholder)
                needsDisplay = true
            }
        }

        static func make() -> TextView {
            let storage = NSTextStorage(), layout = NSLayoutManager()
            let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
            container.widthTracksTextView = true
            container.lineFragmentPadding = 0
            storage.addLayoutManager(layout)
            layout.addTextContainer(container)
            let editor = TextView(frame: .zero, textContainer: container)
            editor.isRichText = false
            editor.importsGraphics = false
            editor.allowsUndo = true
            editor.drawsBackground = false
            editor.font = .preferredFont(forTextStyle: .body)
            editor.textColor = .labelColor
            editor.textContainerInset = .zero
            editor.isVerticallyResizable = true
            editor.autoresizingMask = .width
            editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.updateDragTypeRegistration()
            return editor
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted { onFocusChange?(true) }
            return accepted
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { onFocusChange?(false) }
            return resigned
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let operation = super.draggingEntered(sender)
            if operation != [], MacClipboard(sender.draggingPasteboard).hasImages {
                onDropTargetChange?(true)
            }
            return operation
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            onDropTargetChange?(false)
            super.draggingExited(sender)
        }

        override func draggingEnded(_ sender: any NSDraggingInfo) {
            onDropTargetChange?(false)
            super.draggingEnded(sender)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            onDropTargetChange?(false)
            return super.performDragOperation(sender)
        }

        /// The height of the text at a width, without touching the layout: the scroll view sizes the
        /// editor, which is narrower while a scroll bar shows. The end of a long text cannot matter.
        func height(width: CGFloat) -> CGFloat {
            let measured = String(string.prefix(4000)) + " " // An empty last line counts as well.
            return ceil((measured as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                            options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                            attributes: [.font: NSFont.preferredFont(forTextStyle: .body)]).height)
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            [.fileURL, .string] + NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }
        }

        /// Both pasting and dropping end here.
        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            let copied = MacClipboard(pasteboard)
            if !copied.text.isEmpty { insertText(copied.text, replacementRange: rangeForUserTextChange) }
            if copied.hasImages { receiveImages?(copied) }
            return !copied.isEmpty
        }

        override func didChangeText() {
            super.didChangeText()
            needsDisplay = true
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty else { return }
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.preferredFont(forTextStyle: .body), .foregroundColor: NSColor.placeholderTextColor]
            (placeholder as NSString).draw(in: bounds, withAttributes: attributes)
        }
    }
}
