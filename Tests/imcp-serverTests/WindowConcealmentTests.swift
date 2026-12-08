import AppKit
import XCTest

/// Stands in for iMCP+ Helper's window, so that concealing it leaves other windows alone.
private final class ConcealedWindow: NSWindow {}

@MainActor
final class WindowConcealmentTests: XCTestCase {
    private let frame = NSRect(x: 100, y: 100, width: 100, height: 100)
    private let style: NSWindow.StyleMask = [.titled, .closable]

    private func assertConcealed(_ window: NSWindow, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(window.alphaValue, 0, file: file, line: line)
        XCTAssertFalse(window.hasShadow, file: file, line: line)
        XCTAssertTrue(window.ignoresMouseEvents, file: file, line: line)
        XCTAssertTrue(window.isExcludedFromWindowsMenu, file: file, line: line)
        XCTAssertEqual(
            window.collectionBehavior,
            [.transient, .ignoresCycle, .fullScreenNone],
            file: file,
            line: line
        )
    }

    /// The helper's window must never be seen, and HomeKit needs it to stay on screen.
    func testAWindowIsConcealedBeforeItAppearsAndStaysSo() {
        WindowConcealment.install(on: ConcealedWindow.self)
        let concealed = ConcealedWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
        concealed.isReleasedWhenClosed = false
        defer { concealed.close() }
        assertConcealed(concealed)

        concealed.alphaValue = 1
        concealed.hasShadow = true
        concealed.ignoresMouseEvents = false
        concealed.isExcludedFromWindowsMenu = false
        concealed.collectionBehavior = [.managed, .participatesInCycle]
        concealed.orderFrontRegardless()
        assertConcealed(concealed)
        XCTAssertTrue(concealed.isVisible)
        XCTAssertTrue(concealed.canBecomeMain)

        let other = NSWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: true)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        XCTAssertEqual(other.alphaValue, 1)
        XCTAssertFalse(other.ignoresMouseEvents)
    }
}
