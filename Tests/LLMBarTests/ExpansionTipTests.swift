import AppKit
import SwiftUI
import XCTest
@testable import LLMBar

@MainActor
final class ExpansionTipTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)

    func testTipSitsOnTheName() {
        let f = expansionTipFrame(name: NSRect(x: 100, y: 200, width: 80, height: 16), tip: NSSize(width: 300, height: 20), padding: 6, visible: screen)
        XCTAssertEqual(f, NSRect(x: 94, y: 198, width: 300, height: 20))
    }

    func testTipStaysOnScreen() {
        let name = NSRect(x: 900, y: 200, width: 80, height: 16)
        XCTAssertEqual(expansionTipFrame(name: name, tip: NSSize(width: 300, height: 20), padding: 6, visible: screen).maxX, 1000)
        let huge = expansionTipFrame(name: name, tip: NSSize(width: 3000, height: 20), padding: 6, visible: screen)
        XCTAssertEqual([huge.minX, huge.width], [0, 1000])
    }

    private func trackers(in v: NSView) -> [ExpansionTipTracker] {
        (v as? ExpansionTipTracker).map { [$0] } ?? v.subviews.flatMap(trackers)
    }

    /// Real layout: a cut-off name gets a tip over itself, a name that fits gets none.
    func testOnlyCutOffNamesGetATipAndItCoversTheName() throws {
        _ = NSApplication.shared
        let long = "gemma-4-26B-A4B-it-UD-Q4_K_M-with-a-very-long-name.gguf"
        let host = NSHostingView(rootView: VStack(alignment: .leading) {
            TruncatedName(text: long)
            TruncatedName(text: "short")
        }.frame(width: 160, height: 80))
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 160, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.orderFrontRegardless()
        defer { ExpansionTip.shared.hide(); w.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let all = trackers(in: host)
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all.compactMap { $0.content?.text }, [long])
        let cut = try XCTUnwrap(all.first { $0.content != nil })
        let short = try XCTUnwrap(all.first { $0.content == nil })
        guard w.screen != nil else { throw XCTSkip("no display") }

        ExpansionTip.shared.show(for: cut)
        let panel = try XCTUnwrap(ExpansionTip.shared.panel)
        let name = w.convertToScreen(cut.convert(cut.bounds, to: nil))
        XCTAssertEqual(panel.frame.minX + ExpansionTip.padding, name.minX, accuracy: 1)
        XCTAssertEqual(panel.frame.midY, name.midY, accuracy: 1)
        XCTAssertGreaterThan(panel.frame.width, name.width)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.isKeyWindow)

        let same = cut.content
        cut.content = same                              // a refresh with the same text keeps it open
        XCTAssertNotNil(ExpansionTip.shared.panel)
        ExpansionTip.shared.schedule(for: short)        // moving to another name closes it
        XCTAssertNil(ExpansionTip.shared.panel)
    }
}
