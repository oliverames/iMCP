import Foundation
import ObjectiveC

/// Keeps every window of a window class invisible and out of reach, from the moment AppKit makes it.
///
/// iMCP Helper needs a window for HomeKit, and nobody should ever see it.
/// Mac Catalyst has no AppKit API, and UIKit makes and changes the window itself,
/// so this replaces the class's initializer and setters through the Objective-C runtime.
/// The window stays on screen as AppKit sees it.
enum WindowConcealment {
    /// `NSWindow.CollectionBehavior`: transient, which Mission Control hides,
    /// ignored by window cycling, and never full screen.
    static let collectionBehavior: UInt = 1 << 3 | 1 << 6 | 1 << 9
    /// `NSWindow.AnimationBehavior.none`, so that nothing animates in as the window appears.
    private static let noAnimation = 2

    /// Conceals every window of `windowClass` that is made from now on, and keeps it that way.
    static func install(on windowClass: AnyClass) {
        replace(windowClass, "setAlphaValue:") { original, selector in
            typealias Setter = @convention(c) (AnyObject, Selector, Double) -> Void
            let set = unsafeBitCast(original, to: Setter.self)
            let block: @convention(block) (AnyObject, Double) -> Void = { window, _ in set(window, selector, 0) }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        pin(windowClass, "setHasShadow:", to: false)
        pin(windowClass, "setIgnoresMouseEvents:", to: true)
        pin(windowClass, "setExcludedFromWindowsMenu:", to: true)
        replace(windowClass, "setCollectionBehavior:") { original, selector in
            typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
            let set = unsafeBitCast(original, to: Setter.self)
            let block: @convention(block) (AnyObject, UInt) -> Void = { window, _ in
                set(window, selector, collectionBehavior)
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
        concealNewWindows(windowClass)
    }

    /// Conceals a window that already exists.
    static func conceal(_ window: NSObject) {
        window.setValue(NSNumber(value: 0.0), forKey: "alphaValue")
        window.setValue(NSNumber(value: false), forKey: "hasShadow")
        window.setValue(NSNumber(value: true), forKey: "ignoresMouseEvents")
        window.setValue(NSNumber(value: true), forKey: "excludedFromWindowsMenu")
        window.setValue(NSNumber(value: collectionBehavior), forKey: "collectionBehavior")
        window.setValue(NSNumber(value: noAnimation), forKey: "animationBehavior")
    }

    private static func pin(_ windowClass: AnyClass, _ setter: String, to value: Bool) {
        replace(windowClass, setter) { original, selector in
            typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
            let set = unsafeBitCast(original, to: Setter.self)
            let block: @convention(block) (AnyObject, ObjCBool) -> Void = { window, _ in
                set(window, selector, ObjCBool(value))
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
    }

    /// Every window goes through the designated initializer, before it can appear.
    private static func concealNewWindows(_ windowClass: AnyClass) {
        replace(windowClass, "initWithContentRect:styleMask:backing:defer:") { original, selector in
            typealias Initializer =
                @convention(c) (
                    UnsafeMutableRawPointer, Selector, CGRect, UInt, UInt, ObjCBool
                ) -> UnsafeMutableRawPointer?
            let initialize = unsafeBitCast(original, to: Initializer.self)
            typealias Block =
                @convention(block) (
                    UnsafeMutableRawPointer, CGRect, UInt, UInt, ObjCBool
                ) -> UnsafeMutableRawPointer?
            // Raw pointers pass the initializer's ownership of the window through untouched.
            let block: Block = { window, frame, style, backing, isDeferred in
                guard let made = initialize(window, selector, frame, style, backing, isDeferred) else { return nil }
                conceal(Unmanaged<NSObject>.fromOpaque(made).takeUnretainedValue())
                return made
            }
            return unsafeBitCast(block, to: AnyObject.self)
        }
    }

    /// Replaces a method of `windowClass` with the block that `makeBlock` returns for the original.
    private static func replace(
        _ windowClass: AnyClass,
        _ name: String,
        _ makeBlock: (IMP, Selector) -> AnyObject
    ) {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(windowClass, selector) else { return }
        let implementation = imp_implementationWithBlock(makeBlock(method_getImplementation(method), selector))
        // Adds the method when the class only inherits it, so that other window classes keep the original.
        if !class_addMethod(windowClass, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }
}
