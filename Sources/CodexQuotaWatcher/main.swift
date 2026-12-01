import AppKit
import Darwin

// A child exiting between a reply and the next request should fail just that refresh.
signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { MenuBarApp() }
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
