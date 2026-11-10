import AppKit

/// Where the grey words go and how much of them fits. Worked out from plain rectangles (Cocoa screen coordinates,
/// origin bottom left) so it can be tested without a screen.
struct GhostLayout: Equatable {
    var frame: CGRect      // the overlay panel
    var label: CGRect      // the text inside the panel
    var fontSize: CGFloat
    var bubble: Bool
    var shown: String      // what is drawn: the whole text, or its tail after "… " when it wouldn't fit

    static let caretLines = 5, bubbleLines = 4
    private static let dot = "●"

    static func make(text: String, listening: Bool = true, caret: CGRect?, field: CGRect?, visible: CGRect,
                     forceBubble: Bool = false) -> GhostLayout {
        let bubble = forceBubble || caret == nil
        let line = caret?.height ?? 20
        let fontSize: CGFloat = bubble ? 14 : min(26, max(11, line * 0.78))
        let font = NSFont.systemFont(ofSize: fontSize)
        let x = bubble ? (field?.minX ?? visible.midX - 200) : (caret?.minX ?? visible.midX)
        let maxWidth: CGFloat = bubble ? 420 : max(120, min(600, (field?.maxX ?? visible.maxX) - x))
        let padX: CGFloat = bubble ? 10 : 0, padY: CGFloat = bubble ? 8 : 2
        // The text field wraps a few points sooner than a bare string measures (its own side padding), so measure
        // narrower than the label will be; otherwise the last line, with the listening dot, is cut off.
        let slack: CGFloat = bubble ? 2 * padX + 6 : 20
        func measure(_ string: String) -> CGRect {
            (string as NSString).boundingRect(with: NSSize(width: maxWidth - slack, height: 100_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        }
        func decorated(_ words: String) -> String { !listening ? words : words.isEmpty ? dot : words + "  " + dot }
        // Caret mode starts on the caret's own line and grows downward; it must never climb back over that line,
        // so it gets only the lines that fit between the caret and the bottom of the screen.
        let top = bubble ? (field?.minY ?? visible.minY + 110) - 6 : (caret?.midY ?? visible.midY) + line / 2
        let lineHeight = ceil(measure("Ag").height)
        let lines = bubble ? bubbleLines : max(1, min(caretLines, Int((top - visible.minY - 2 * padY) / lineHeight)))
        let limit = CGFloat(lines) * lineHeight + 1
        var shown = decorated(text)
        var rect = measure(shown)
        if rect.height > limit {
            // Keep the newest words: drop from the front, by whole words, until what's left fits.
            let words = text.split(separator: " ", omittingEmptySubsequences: true)
            var low = 1, high = max(1, words.count - 1) // words dropped; at least one word always stays
            while low < high {
                let mid = (low + high) / 2
                if measure(decorated("… " + words[mid...].joined(separator: " "))).height > limit { low = mid + 1 } else { high = mid }
            }
            shown = decorated("… " + words[min(low, words.count - 1)...].joined(separator: " "))
            rect = measure(shown)
        }
        let width = min(maxWidth, max(40, ceil(rect.width) + slack))
        let height = max(bubble ? 20 : line, min(ceil(rect.height), limit)) + 2 * padY
        var y = top - height
        // Under the field when there's room, otherwise above it rather than on top of it.
        if bubble, y < visible.minY, let field { y = min(field.maxY + 6, visible.maxY - height) }
        let frame = CGRect(x: min(max(x, visible.minX), visible.maxX - width), y: max(visible.minY, y), width: width, height: height)
        return GhostLayout(frame: frame, label: CGRect(x: padX, y: padY, width: width - 2 * padX, height: height - 2 * padY),
                           fontSize: fontSize, bubble: bubble, shown: shown)
    }
}

private final class GhostPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
final class Ghost {
    private let panel = GhostPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let label = NSTextField(wrappingLabelWithString: "")
    private var target = CaretTarget(pid: 0)
    private var bubble = false
    private var pulse: Timer?
    private var revision = 0
    init() {
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hasShadow = false
        label.isSelectable = false; label.maximumNumberOfLines = 0
        panel.contentView?.wantsLayer = true
        panel.contentView?.addSubview(label)
    }
    func show(at target: CaretTarget, forceBubble: Bool = false) {
        revision += 1; self.target = target; bubble = forceBubble || target.caret == nil
        panel.alphaValue = 1; update("")
        panel.orderFrontRegardless()
        pulse?.invalidate()
        pulse = Timer.scheduledTimer(withTimeInterval: 0.65, repeats: true) { [weak self] _ in
            guard let self else { return }
            let text = NSMutableAttributedString(attributedString: self.label.attributedStringValue)
            if text.length > 0 {
                let range = NSRange(location: text.length - 1, length: 1)
                let old = text.attribute(.foregroundColor, at: text.length - 1, effectiveRange: nil) as? NSColor
                let alpha: CGFloat = (old?.alphaComponent ?? 1) > 0.5 ? 0.3 : 0.9
                text.addAttribute(.foregroundColor, value: (self.label.textColor ?? .gray).withAlphaComponent(alpha), range: range)
                self.label.attributedStringValue = text
            }
        }
    }
    func update(_ text: String, listening: Bool = true) {
        let anchor = target.caret.map { CGPoint(x: $0.midX, y: $0.midY) }
            ?? target.frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        apply(GhostLayout.make(text: text, listening: listening, caret: target.caret, field: target.frame, visible: visible, forceBubble: bubble))
    }
    func apply(_ layout: GhostLayout, appearance: NSAppearance? = nil) {
        if let appearance { panel.appearance = appearance }
        label.font = NSFont.systemFont(ofSize: layout.fontSize)
        label.textColor = layout.bubble ? NSColor.white.withAlphaComponent(0.72) : NSColor.labelColor.withAlphaComponent(0.45)
        label.stringValue = layout.shown
        panel.setFrame(layout.frame, display: true)
        panel.contentView?.layer?.backgroundColor = layout.bubble ? NSColor.black.withAlphaComponent(0.85).cgColor : NSColor.clear.cgColor
        panel.contentView?.layer?.cornerRadius = layout.bubble ? 10 : 0
        label.frame = layout.label
    }
    /// The overlay as it is drawn right now, without putting anything on screen (for picture tests).
    func picture() -> NSBitmapImageRep? {
        guard let view = panel.contentView, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
    func hide(fade: Bool = false) {
        revision += 1; let rev = revision
        pulse?.invalidate(); pulse = nil; label.alphaValue = 1
        if fade {
            NSAnimationContext.runAnimationGroup({ context in context.duration = 0.15; self.panel.animator().alphaValue = 0 }) {
                if self.revision == rev { self.panel.orderOut(nil) }
            }
        } else { panel.orderOut(nil) }
    }
    /// A short message in the bubble (a paste that didn't land, nothing heard, no microphone); gone after 3 s.
    func notice(_ message: String, at target: CaretTarget) {
        show(at: target, forceBubble: true); pulse?.invalidate(); pulse = nil
        update(message, listening: false)
        let rev = revision
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.revision == rev { self.hide() } }
    }
}
