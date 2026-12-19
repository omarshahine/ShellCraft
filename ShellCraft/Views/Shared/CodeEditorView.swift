import SwiftUI

struct CodeEditorView: View {
    @Binding var text: String
    let language: String
    var lineNumbers: Bool = true
    var isEditable: Bool = true

    var body: some View {
        Group {
            if lineNumbers {
                NumberedCodeEditor(text: $text, isEditable: isEditable)
            } else {
                TextEditor(text: isEditable ? $text : .constant(text))
                    .font(.system(.body, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .disabled(!isEditable)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(.tertiary, lineWidth: 0.5)
        )
    }
}

private struct NumberedCodeEditor: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> CodeEditorScrollView {
        let scroll = CodeEditorScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let editor = NSTextView(usingTextLayoutManager: false)
        editor.frame.size = scroll.contentSize
        editor.autoresizingMask = .width
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 3, height: 8)
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.setAccessibilityLabel("Code Editor")
        editor.delegate = context.coordinator
        scroll.documentView = editor

        let ruler = CodeEditorRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.clientView = editor
        ruler.updateLineStarts("")
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return scroll
    }

    func updateNSView(_ scroll: CodeEditorScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        editor.isEditable = isEditable
        if editor.string != text {
            let selection = editor.selectedRange()
            editor.string = text
            let length = (text as NSString).length
            let location = min(selection.location, length)
            editor.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
            (scroll.verticalRulerView as? CodeEditorRuler)?.updateLineStarts(text)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            (editor.enclosingScrollView?.verticalRulerView as? CodeEditorRuler)?
                .updateLineStarts(editor.string)
            text.wrappedValue = editor.string
        }
    }
}

private final class CodeEditorScrollView: NSScrollView {
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        verticalRulerView?.needsDisplay = true
    }
}

final class CodeEditorRuler: NSRulerView {
    private var lineStarts = [0]

    func updateLineStarts(_ text: String) {
        lineStarts = Self.logicalLineStarts(in: text)
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let numberWidth = (String(lineStarts.count) as NSString).size(withAttributes: [.font: font]).width
        ruleThickness = max(34, ceil(numberWidth) + 12)
        needsDisplay = true
    }

    static func logicalLineStarts(in text: String) -> [Int] {
        let string = text as NSString
        var starts = [0]
        var index = 0
        while index < string.length {
            var end = 0
            var contentEnd = 0
            string.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: index, length: 0))
            if end > contentEnd { starts.append(end) }
            index = end
        }
        return starts
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        NSColor.quaternaryLabelColor.withAlphaComponent(0.08).setFill()
        rect.fill()
        guard let editor = clientView as? NSTextView else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]

        for label in labels(in: editor.visibleRect, editor: editor) {
            let frame = convert(label.frame, from: editor)
            let title = String(label.number) as NSString
            let size = title.size(withAttributes: attributes)
            title.draw(at: NSPoint(x: bounds.maxX - size.width - 6,
                                   y: frame.midY - size.height / 2), withAttributes: attributes)
        }
    }

    func labels(in viewport: NSRect, editor: NSTextView) -> [(number: Int, frame: NSRect)] {
        guard let layout = editor.layoutManager, let container = editor.textContainer else { return [] }
        let origin = editor.textContainerOrigin
        let visible = viewport.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        var labels: [(Int, NSRect)] = []
        layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, range, _ in
            let character = layout.characterIndexForGlyph(at: range.location)
            // A wrapped continuation has a fragment but no logical line start.
            if let index = self.lineIndex(at: character) {
                labels.append((index + 1, rect.offsetBy(dx: origin.x, dy: origin.y)))
            }
        }

        if lineStarts.last == (editor.string as NSString).length,
           layout.extraLineFragmentTextContainer === container,
           layout.extraLineFragmentRect.intersects(visible) {
            labels.append((lineStarts.count, layout.extraLineFragmentRect.offsetBy(dx: origin.x, dy: origin.y)))
        }
        return labels
    }

    private func lineIndex(at character: Int) -> Int? {
        var lower = 0
        var upper = lineStarts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lineStarts[middle] == character { return middle }
            if lineStarts[middle] < character {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return nil
    }
}
