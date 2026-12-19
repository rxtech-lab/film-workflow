import AppKit
import RxAgentSDK
import SwiftUI

/// The draft and its selection use UTF-16 offsets in the portable token string.
/// TextKit sees a single attachment character for each preset, so arrow keys,
/// deletion, text selection and undo all work on whole chips.
struct AgentPresetEditor: NSViewRepresentable {
    enum Command { case up, down, tab, submit, escape }

    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var height: CGFloat
    var completionsVisible: Bool
    var acceptsAttachments: Bool
    var onAddAttachments: ([AgentAttachment]) -> Void
    var onError: (String) -> Void
    var onCommand: (Command) -> Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = PresetTextView()
        view.delegate = view
        view.drawsBackground = false
        view.isRichText = true
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: 0, height: 2)
        view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.setAccessibilityIdentifier("agent-preset-editor")
        view.setAccessibilityLabel(String(localized: "Message the agent"))
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? PresetTextView)?.update(self)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        guard let view = scroll.documentView as? PresetTextView else { return }
        view.editor = nil
        view.delegate = nil
        view.undoManager?.removeAllActions()
        scroll.documentView = nil
    }
}

/// The single source of truth for converting between draft and display ranges.
struct AgentPresetText {
    let text: String
    let mentions: [(range: NSRange, preset: AgentPreset)]
    static let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor
    ]

    init(_ text: String) {
        self.text = text
        mentions = AgentPreset.mentions(in: text)
    }

    init(_ storage: NSAttributedString) {
        let draft = NSMutableString(string: storage.string)
        var chips: [(NSRange, AgentPreset)] = []
        var offset = 0
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let chip = (value as? NSTextAttachment)?.attachmentCell as? PresetCell else { return }
            let token = chip.preset.token
            let location = range.location + offset
            draft.replaceCharacters(in: NSRange(location: location, length: 1), with: token)
            chips.append((NSRange(location: location, length: token.utf16.count), chip.preset))
            offset += token.utf16.count - 1
        }
        text = draft as String
        mentions = chips
    }

    func attributed() -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: Self.attributes)
        for (range, preset) in mentions.reversed() {
            let attachment = NSTextAttachment()
            attachment.attachmentCell = PresetCell(preset)
            result.replaceCharacters(in: range, with: NSAttributedString(attachment: attachment))
        }
        return result
    }

    func draftRange(_ range: NSRange) -> NSRange {
        func expand(_ index: Int) -> Int {
            var result = index
            for mention in mentions where mention.range.location < result {
                result += mention.range.length - 1
            }
            return result
        }
        return NSRange(expand(range.location)..<expand(NSMaxRange(range)))
    }

    func displayRange(_ range: NSRange) -> NSRange {
        func collapse(_ index: Int) -> Int {
            var result = min(text.utf16.count, index)
            for mention in mentions where mention.range.location < index {
                result -= min(index, NSMaxRange(mention.range)) - mention.range.location - 1
            }
            return result
        }
        return NSRange(collapse(range.location)..<collapse(NSMaxRange(range)))
    }
}

private final class PresetCell: NSTextAttachmentCell {
    let preset: AgentPreset

    init(_ preset: AgentPreset) {
        self.preset = preset
        let label = NSAttributedString(string: "@\(preset.name)", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.controlAccentColor
        ])
        let size = NSSize(width: ceil(label.size().width) + 12, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.controlAccentColor.withAlphaComponent(0.13).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.3).setStroke()
            path.stroke()
            label.draw(at: NSPoint(x: 6, y: (rect.height - label.size().height) / 2))
            return true
        }
        image.accessibilityDescription = label.string
        super.init(imageCell: image)
    }

    required init(coder: NSCoder) { fatalError("Preset cells are created from draft tokens") }

    nonisolated override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: -5) }
}

private final class PresetTextView: NSTextView, NSTextViewDelegate {
    var editor: AgentPresetEditor?
    private var draft = AgentPresetText("")
    private var applying = false
    private let draftUndo = UndoManager()
    override var undoManager: UndoManager? { draftUndo }

    func update(_ newValue: AgentPresetEditor) {
        let initial = editor == nil
        editor = newValue
        guard !hasMarkedText() else { return }
        let changed = draft.text != newValue.text
        guard initial || changed || draft.draftRange(selectedRange()) != newValue.selection else { return }
        applying = true
        defer { applying = false }
        if initial || changed {
            draft = AgentPresetText(newValue.text)
            if initial {
                textStorage?.setAttributedString(draft.attributed())
            } else {
                breakUndoCoalescing()
                insertText(draft.attributed(), replacementRange: NSRange(location: 0, length: string.utf16.count))
                window?.makeFirstResponder(self)
            }
            typingAttributes = AgentPresetText.attributes
        }
        setSelectedRange(draft.displayRange(newValue.selection))
        scrollRangeToVisible(selectedRange())
        measureHeight()
    }

    func textDidChange(_ notification: Notification) {
        measureHeight()
        guard !applying, !hasMarkedText(), let editor, let textStorage else { return }
        draft = AgentPresetText(textStorage)
        editor.text = draft.text
        editor.selection = draft.draftRange(selectedRange())
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !applying, !hasMarkedText(), let editor else { return }
        typingAttributes = AgentPresetText.attributes
        editor.selection = draft.draftRange(selectedRange())
    }

    override func setFrameSize(_ newSize: NSSize) {
        let resized = newSize.width != frame.width
        super.setFrameSize(newSize)
        if resized { measureHeight() }
    }

    private func measureHeight() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let editor, let layoutManager, let textContainer else { return }
            layoutManager.ensureLayout(for: textContainer)
            let bottom = max(layoutManager.usedRect(for: textContainer).maxY, layoutManager.extraLineFragmentRect.maxY)
            let height = min(160, max(44, ceil(bottom + textContainerInset.height * 2)))
            if editor.height != height { editor.height = height }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        String(localized: "Ask the agent…  @ presets  / commands").draw(at: textContainerOrigin, withAttributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor
        ])
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, event.modifierFlags.contains(.shift), !hasMarkedText() {
            insertText("\n", replacementRange: selectedRange())
            return
        }
        super.keyDown(with: event)
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !hasMarkedText(), let editor else { return false }
        switch selector {
        case #selector(insertNewline(_:)): return editor.onCommand(.submit)
        case #selector(insertTab(_:)): return editor.onCommand(.tab)
        case #selector(cancelOperation(_:)): return editor.onCommand(.escape)
        case #selector(moveUp(_:)), #selector(moveDown(_:)):
            let up = selector == #selector(moveUp(_:))
            if !editor.completionsVisible {
                guard selectedRange().length == 0, selectedRange().location == (up ? 0 : string.utf16.count)
                        || !string.contains("\n") else { return false }
            }
            return editor.onCommand(up ? .up : .down)
        default: return false
        }
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return false }
        let selection = storage.attributedSubstring(from: selectedRange())
        return pboard.setString(AgentPresetText(selection).text, forType: .string)
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        editor?.acceptsAttachments == true ? [.fileURL, .png, .tiff, .string] : [.string]
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string, let string = pboard.string(forType: .string) {
            insertText(AgentPresetText(string).attributed(), replacementRange: selectedRange())
            return true
        }
        guard let editor, editor.acceptsAttachments else { return false }
        do {
            let attachments = try AgentComposerAttachment.pastedImages(from: pboard)
            guard !attachments.isEmpty else { return false }
            editor.onAddAttachments(attachments)
        } catch {
            editor.onError(error.localizedDescription)
        }
        return true
    }
}
