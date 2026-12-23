import AppKit
import SwiftUI

// A one-line name that, only when it is actually cut off, shows its full text on hover, laid
// exactly over the name the way Finder does it. SwiftUI's .help can't do this: it opens wherever
// the mouse is, so the same name gets its title in a different place every time.

private struct FullWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
private struct ShownWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct TruncatedName: View {
    let text: String
    var font: Font = .body
    var mode: Text.TruncationMode = .middle

    @Environment(\.theme) private var theme
    @State private var fullWidth: CGFloat = 0
    @State private var shownWidth: CGFloat = 0

    private var truncated: Bool { fullWidth > shownWidth + 0.5 && shownWidth > 0 }

    var body: some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .truncationMode(mode)
            .background(GeometryReader { g in Color.clear.preference(key: ShownWidthKey.self, value: g.size.width) })
            .background(
                // the same text at its natural width, invisible, to learn whether we are cut off
                Text(text).font(font).lineLimit(1).fixedSize().hidden()
                    .background(GeometryReader { g in Color.clear.preference(key: FullWidthKey.self, value: g.size.width) })
                    .frame(width: 0, alignment: .leading)
                    .clipped()
            )
            .onPreferenceChange(FullWidthKey.self) { fullWidth = $0 }
            .onPreferenceChange(ShownWidthKey.self) { shownWidth = $0 }
            .overlay(ExpansionTipAnchor(content: truncated ? .init(text: text, font: font, theme: theme) : nil))
    }
}

// MARK: - Expansion tip

struct ExpansionTipContent {
    let text: String
    let font: Font
    let theme: Theme
}

/// Where the tip goes: its text starts exactly where the name starts, on the same line. Shifted
/// left only as far as needed to stay on screen. Screen coordinates.
func expansionTipFrame(name: NSRect, tip: NSSize, padding: CGFloat, visible: NSRect) -> NSRect {
    let width = min(tip.width, visible.width)
    let x = max(visible.minX, min(name.minX - padding, visible.maxX - width))
    return NSRect(x: x, y: name.midY - tip.height / 2, width: width, height: tip.height)
}

/// An invisible view exactly over the name. It watches the mouse but never takes a click.
struct ExpansionTipAnchor: NSViewRepresentable {
    let content: ExpansionTipContent?
    func makeNSView(context: Context) -> ExpansionTipTracker { ExpansionTipTracker() }
    func updateNSView(_ v: ExpansionTipTracker, context: Context) { v.content = content }
    static func dismantleNSView(_ v: ExpansionTipTracker, coordinator: ()) { ExpansionTip.shared.hide(for: v) }
}

final class ExpansionTipTracker: NSView {
    var content: ExpansionTipContent? {
        // A refresh that changes nothing must not make an open tip blink.
        didSet { if content?.text != oldValue?.text { ExpansionTip.shared.hide(for: self) } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { ExpansionTip.shared.schedule(for: self) }
    override func mouseExited(with event: NSEvent) { ExpansionTip.shared.hide(for: self) }
    override func viewDidMoveToWindow() { if window == nil { ExpansionTip.shared.hide(for: self) } }
}

/// The one tip in the app, so two can never be open at once.
@MainActor
final class ExpansionTip {
    static let shared = ExpansionTip()
    static let padding: CGFloat = 6
    private static let delay: TimeInterval = 0.45

    private(set) var panel: NSPanel?
    private weak var owner: ExpansionTipTracker?
    private var timer: Timer?
    private var monitor: Any?

    func schedule(for view: ExpansionTipTracker) {
        hide()
        guard view.content != nil else { return }
        owner = view
        timer = Timer.scheduledTimer(withTimeInterval: Self.delay, repeats: false) { [weak self, weak view] _ in
            MainActor.assumeIsolated { if let self, let view, self.owner === view { self.show(for: view) } }
        }
    }

    func show(for view: ExpansionTipTracker) {
        guard let content = view.content, let window = view.window, window.isVisible, let screen = window.screen else { return }
        owner = view
        let host = NSHostingView(rootView: ExpansionTipView(content: content))
        host.appearance = view.effectiveAppearance
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.contentView = host
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        let name = window.convertToScreen(view.convert(view.bounds, to: nil))
        p.setFrame(expansionTipFrame(name: name, tip: host.fittingSize, padding: Self.padding, visible: screen.visibleFrame), display: true)
        window.addChildWindow(p, ordered: .above)   // follows and closes with the popover, never takes focus
        panel = p
        // Scrolling moves the name away from under the tip, and a click is about to change the view.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            MainActor.assumeIsolated { self?.hide() }
            return e
        }
    }

    func hide(for view: ExpansionTipTracker) { if owner === view { hide() } }

    func hide() {
        timer?.invalidate()
        timer = nil
        owner = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        panel = nil
    }
}

private struct ExpansionTipView: View {
    let content: ExpansionTipContent
    var body: some View {
        Text(content.text)
            .font(content.font)
            .fontDesign(content.theme.fontDesign)
            .lineLimit(1)
            .padding(.horizontal, ExpansionTip.padding)
            .padding(.vertical, 2)
            .background(content.theme.ground ?? Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.18)))
    }
}
