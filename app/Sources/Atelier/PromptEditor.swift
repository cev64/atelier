import AppKit
import SwiftUI

/// Multi-line prompt field: Return sends, Shift/Option-Return inserts a newline.
/// Grows with its content up to `maxHeight`, then scrolls. Pasted or dropped images go to
/// `onImages` (which returns false to fall back to normal text handling).
struct PromptEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var placeholder: String
    var focusToken: Int
    var font: NSFont = .systemFont(ofSize: 15)
    var minHeight: CGFloat = 24
    var maxHeight: CGFloat = 220
    var onSubmit: () -> Void
    var onImages: ((NSPasteboard) -> Bool)?
    var onDragTargeted: ((Bool) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.scrollerStyle = .overlay

        let tv = SubmitTextView()
        tv.delegate = context.coordinator
        tv.onSubmit = { context.coordinator.parent.onSubmit() }
        tv.onImages = { context.coordinator.parent.onImages?($0) ?? false }
        tv.onDragTargeted = { context.coordinator.parent.onDragTargeted?($0) }
        tv.registerForDraggedTypes([.fileURL, .png, .tiff])
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.font = font
        tv.textColor = .dynamic(light: 0x141413, dark: 0xFAF9F5)
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.textContainerInset = NSSize(width: 0, height: 2)
        tv.textContainer?.lineFragmentPadding = 0
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.insertionPointColor = Theme.nsAccent
        tv.placeholder = placeholder
        tv.placeholderFont = font
        tv.string = text
        scroll.documentView = tv
        context.coordinator.textView = tv
        DispatchQueue.main.async {
            tv.window?.makeFirstResponder(tv)
            context.coordinator.recalcHeight()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = context.coordinator.textView else { return }
        if tv.string != text {
            tv.string = text
            tv.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            tv.needsDisplay = true
            DispatchQueue.main.async { context.coordinator.recalcHeight() }
        }
        if tv.placeholder != placeholder {
            tv.placeholder = placeholder
            tv.needsDisplay = true
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PromptEditor
        weak var textView: SubmitTextView?
        var lastFocusToken: Int

        init(_ parent: PromptEditor) {
            self.parent = parent
            self.lastFocusToken = parent.focusToken
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            if parent.text != tv.string { parent.text = tv.string }
            recalcHeight()
        }

        func recalcHeight() {
            guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc).height + tv.textContainerInset.height * 2
            let h = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.height - h) > 0.5 {
                parent.height = h
            }
        }
    }
}

final class SubmitTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onImages: ((NSPasteboard) -> Bool)?
    var onDragTargeted: ((Bool) -> Void)?
    var placeholder: String = ""
    var placeholderFont: NSFont = .systemFont(ofSize: 15)

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn && !hasMarkedText() {
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.shift) || mods.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
                return
            }
            if mods.isEmpty || mods == .numericPad || mods == .function {
                onSubmit?()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        if onImages?(.general) == true { return }
        super.paste(sender)
    }

    // Image drags over the prompt attach instead of inserting a file path.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard AppModel.pasteboardHasImage(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
        onDragTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        AppModel.pasteboardHasImage(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragTargeted?(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDragTargeted?(false)
        if AppModel.pasteboardHasImage(sender.draggingPasteboard), onImages?(sender.draggingPasteboard) == true {
            return true
        }
        return super.performDragOperation(sender)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: placeholderFont,
            .foregroundColor: NSColor.dynamic(light: 0x73726C, 0.85, dark: 0xA6A39A, 0.8),
        ]
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
                             y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: attrs)
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }
}
