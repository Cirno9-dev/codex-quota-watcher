import AppKit
import ApplicationServices

@MainActor
enum KittyNativeWindow {
    // Accessibility exposes window actions, but no public attribute for the Core Graphics ID.
    // Resolve the system bridge at runtime so an unavailable symbol simply disables this route.
    private typealias GetWindowID =
        @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindowID: GetWindowID? = {
        guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.HIServices" as CFString),
            let symbol = CFBundleGetFunctionPointerForName(
                bundle, "_AXUIElementGetWindow" as CFString)
        else { return nil }
        return unsafeBitCast(symbol, to: GetWindowID.self)
    }()
    private static var requestedAccess = false

    private static func windowID(_ window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        return getWindowID?(window, &id) == .success ? id : nil
    }

    static func isFront(_ id: CGWindowID, in host: NSRunningApplication) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == host.processIdentifier
        else { return false }
        let app = AXUIElementCreateApplication(host.processIdentifier)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
                == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }
        return windowID(value as! AXUIElement) == id
    }

    /// Returns whether this exact window already had focus, or nil if it could not be raised.
    static func raise(_ id: CGWindowID, in host: NSRunningApplication) -> Bool? {
        guard getWindowID != nil else { return nil }
        if !AXIsProcessTrusted() {
            if !requestedAccess {
                requestedAccess = true
                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            }
            return nil
        }
        let app = AXUIElementCreateApplication(host.processIdentifier)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
            let windows = value as? [AXUIElement],
            let window = windows.first(where: { windowID($0) == id })
        else { return nil }
        if isFront(id, in: host) { return true }
        _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        guard host.isActive || host.activate(options: [.activateIgnoringOtherApps]) else {
            return nil
        }
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success else {
            return nil
        }
        return false
    }
}
