import CoreGraphics
import Darwin
import Foundation

/// Accessibility for the Messages window, for iMCP Helper.
///
/// Messages has no scripting or App Intents route for a tapback, a threaded reply, an edit, or Undo Send,
/// and the private route (IMCore, as BlueBubbles does it) needs System Integrity Protection off.
/// What remains is what a person can do in the window, so the helper does that through macOS Accessibility.
/// The sandboxed iMCP app can't hold that permission; the helper is not sandboxed and can.
///
/// The Mac Catalyst SDK has no Accessibility headers although the framework is in the process,
/// so the functions are looked up by name at run time.
enum LiveAccessibility {
    typealias Element = AnyObject

    nonisolated(unsafe) private static let handle = dlopen(
        "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
        RTLD_NOW
    )

    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        guard let handle, let address = dlsym(handle, name) else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    private static let isTrustedWithOptions = symbol(
        "AXIsProcessTrustedWithOptions",
        as: (@convention(c) (CFDictionary?) -> UInt8).self
    )
    private static let createApplication = symbol(
        "AXUIElementCreateApplication",
        as: (@convention(c) (pid_t) -> Unmanaged<AnyObject>).self
    )
    private static let copyAttribute = symbol(
        "AXUIElementCopyAttributeValue",
        as: (@convention(c) (AnyObject, CFString, UnsafeMutablePointer<CFTypeRef?>) -> Int32).self
    )
    private static let copyMultiple = symbol(
        "AXUIElementCopyMultipleAttributeValues",
        as: (@convention(c) (AnyObject, CFArray, UInt32, UnsafeMutablePointer<CFArray?>) -> Int32).self
    )
    private static let copyActionNames = symbol(
        "AXUIElementCopyActionNames",
        as: (@convention(c) (AnyObject, UnsafeMutablePointer<CFArray?>) -> Int32).self
    )
    private static let performAction = symbol(
        "AXUIElementPerformAction",
        as: (@convention(c) (AnyObject, CFString) -> Int32).self
    )
    private static let setAttribute = symbol(
        "AXUIElementSetAttributeValue",
        as: (@convention(c) (AnyObject, CFString, CFTypeRef) -> Int32).self
    )
    private static let setTimeout = symbol(
        "AXUIElementSetMessagingTimeout",
        as: (@convention(c) (AnyObject, Float) -> Int32).self
    )
    private static let valueGetValue = symbol(
        "AXValueGetValue",
        as: (@convention(c) (AnyObject, Int32, UnsafeMutableRawPointer) -> UInt8).self
    )

    /// Whether the symbols exist in this process.
    static var isAvailable: Bool {
        isTrustedWithOptions != nil && createApplication != nil && copyAttribute != nil && performAction != nil
    }

    /// Whether this process may use Accessibility. With `prompt`, macOS asks the person once.
    static func isTrusted(prompt: Bool) -> Bool {
        guard let isTrustedWithOptions else { return false }
        let options = ["AXTrustedCheckOptionPrompt" as CFString: prompt as CFBoolean] as CFDictionary
        return isTrustedWithOptions(options) != 0
    }

    static func application(pid: pid_t) -> Element? {
        guard let createApplication else { return nil }
        let element = createApplication(pid).takeRetainedValue()
        _ = setTimeout?(element, 3)
        return element
    }

    static func attribute(_ name: String, of element: Element) -> CFTypeRef? {
        guard let copyAttribute else { return nil }
        var value: CFTypeRef?
        guard copyAttribute(element, name as CFString, &value) == 0 else { return nil }
        return value
    }

    static func attributes(_ names: [String], of element: Element) -> [CFTypeRef?] {
        guard let copyMultiple else { return names.map { attribute($0, of: element) } }
        var values: CFArray?
        guard copyMultiple(element, names as CFArray, 0, &values) == 0, let array = values as? [AnyObject],
            array.count == names.count
        else { return names.map { _ in nil } }
        return array
    }

    static func actions(of element: Element) -> [String] {
        guard let copyActionNames else { return [] }
        var names: CFArray?
        guard copyActionNames(element, &names) == 0 else { return [] }
        return (names as? [String]) ?? []
    }

    static func perform(_ action: String, on element: Element) -> Bool {
        performAction?(element, action as CFString) == 0
    }

    static func set(_ name: String, to value: CFTypeRef, on element: Element) -> Bool {
        setAttribute?(element, name as CFString, value) == 0
    }

    /// An AXValue holding a point (type 1) or a size (type 2).
    static func point(_ value: CFTypeRef?) -> CGPoint? {
        guard let value, let valueGetValue else { return nil }
        var point = CGPoint.zero
        return valueGetValue(value, 1, &point) != 0 ? point : nil
    }

    static func size(_ value: CFTypeRef?) -> CGSize? {
        guard let value, let valueGetValue else { return nil }
        var size = CGSize.zero
        return valueGetValue(value, 2, &size) != 0 ? size : nil
    }
}

/// One element of Messages' window, read through Accessibility.
final class LiveMessagesNode: MessagesUINode, @unchecked Sendable {
    private let element: AnyObject
    private lazy var snapshot: [CFTypeRef?] = LiveAccessibility.attributes(Self.names, of: element)

    private static let names = [
        "AXRole", "AXTitle", "AXDescription", "AXValue", "AXHelp", "AXEnabled", "AXPosition", "AXSize",
    ]

    init(_ element: AnyObject) { self.element = element }

    private func string(_ index: Int) -> String? {
        (snapshot[index] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    var role: String { string(0) ?? "" }
    var title: String { string(1) ?? "" }
    var texts: [String] { [2, 1, 3, 4].compactMap(string) }
    var isEnabled: Bool { (snapshot[5] as? Bool) ?? true }

    var frame: CGRect? {
        guard let origin = LiveAccessibility.point(snapshot[6]), let size = LiveAccessibility.size(snapshot[7])
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    var children: [any MessagesUINode] {
        guard let array = LiveAccessibility.attribute("AXChildren", of: element) as? [AnyObject] else { return [] }
        return array.map { LiveMessagesNode($0) }
    }

    var parent: (any MessagesUINode)? {
        LiveAccessibility.attribute("AXParent", of: element).map { LiveMessagesNode($0 as AnyObject) }
    }

    var actionNames: [String] { LiveAccessibility.actions(of: element) }

    func perform(_ action: String) -> Bool { LiveAccessibility.perform(action, on: element) }

    var stringValue: String? { LiveAccessibility.attribute("AXValue", of: element) as? String }

    func setStringValue(_ value: String) -> Bool {
        LiveAccessibility.set("AXValue", to: value as CFString, on: element)
    }
}

/// The real Messages app: opens conversations, reads its window, and presses keys in it.
struct LiveMessagesEnvironment: MessagesUIEnvironment {
    private static let messagesPath = "/System/Applications/Messages.app/Contents/MacOS/Messages"

    func openConversation(_ url: String) throws {
        guard let parsed = URL(string: url), ["imessage", "sms"].contains(parsed.scheme) else {
            throw MessagesUIError("That isn't a Messages link.")
        }
        var pid: pid_t = 0
        let arguments = ["/usr/bin/open", url]
        let argv = arguments.map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        let status = posix_spawn(&pid, "/usr/bin/open", nil, nil, argv, environ)
        guard status == 0 else {
            throw MessagesUIError("iMCP couldn't ask macOS to open Messages: \(String(cString: strerror(status))).")
        }
        var exitStatus: Int32 = 0
        waitpid(pid, &exitStatus, 0)
        guard exitStatus == 0 else { throw MessagesUIError("macOS couldn't open the conversation in Messages.") }
    }

    func application() throws -> any MessagesUINode {
        guard LiveAccessibility.isAvailable else {
            throw MessagesUIError("Accessibility isn't available to iMCP Helper on this Mac.")
        }
        guard LiveAccessibility.isTrusted(prompt: false) else {
            _ = LiveAccessibility.isTrusted(prompt: true)
            throw MessagesUIError(
                "iMCP Helper needs Accessibility to work in Messages. Turn on iMCP Helper in System Settings > Privacy & Security > Accessibility, then try again. Nothing was changed."
            )
        }
        // `open` returns before a launching Messages has a process to look up.
        var pid = Self.messagesPID()
        for _ in 0 ..< 16 where pid == nil {
            usleep(500_000)
            pid = Self.messagesPID()
        }
        guard let pid, let element = LiveAccessibility.application(pid: pid) else {
            throw MessagesUIError("Messages isn't running. Nothing was changed.")
        }
        return LiveMessagesNode(element)
    }

    func focusedElement() -> (any MessagesUINode)? {
        guard let pid = Self.messagesPID(), let app = LiveAccessibility.application(pid: pid),
            let focused = LiveAccessibility.attribute("AXFocusedUIElement", of: app)
        else { return nil }
        return LiveMessagesNode(focused as AnyObject)
    }

    func press(_ key: MessagesUIKey) -> Bool {
        guard let pid = Self.messagesPID() else { return false }
        let code: CGKeyCode = key == .returnKey ? 36 : 53
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
            let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        else { return false }
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// The process ID of Messages, from the process table, since the Mac Catalyst SDK has no `NSWorkspace`.
    static func messagesPID() -> pid_t? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            if length > 0,
                String(decoding: path.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) == messagesPath
            {
                return pid
            }
        }
        return nil
    }
}
