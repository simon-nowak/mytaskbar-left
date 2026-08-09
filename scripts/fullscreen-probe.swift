// ponytail: throwaway probe to answer one question by observation. Delete after use.
import AppKit

guard CommandLine.arguments.count == 2,
      let config = ["a", "b", "c"].first(where: { $0 == CommandLine.arguments[1] })
else {
    print("usage: swift scripts/fullscreen-probe.swift <a|b|c>")
    print("  a: baseline [.canJoinAllSpaces, .stationary, .ignoresCycle]")
    print("  b: baseline + .fullScreenPrimary")
    print("  c: baseline + .canJoinAllApplications")
    exit(1)
}

var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
var label = "probe: a (baseline)"
if config == "b" {
    behavior.insert(.fullScreenPrimary)
    label = "probe: b (+fullScreenPrimary)"
} else if config == "c" {
    behavior.insert(.canJoinAllApplications)
    label = "probe: c (+canJoinAllApplications)"
}

let screens = NSScreen.screens
guard !screens.isEmpty else {
    print("no screens found")
    exit(1)
}
let screen = screens.min { $0.frame.width < $1.frame.width }!
if screens.count == 1 {
    print("only one screen present; using it")
}
let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let width: CGFloat = 1440
let height: CGFloat = 40
let originX = screen.frame.minX + (screen.frame.width - width) / 2
let originY = screen.frame.minY
let frame = NSRect(x: originX, y: originY, width: width, height: height)

let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
window.collectionBehavior = behavior
window.isOpaque = true
window.hasShadow = false
window.backgroundColor = NSColor(red: 1, green: 0, blue: 1, alpha: 1)
window.ignoresMouseEvents = true

let textField = NSTextField(labelWithString: label)
textField.font = .boldSystemFont(ofSize: 18)
textField.textColor = .black
textField.sizeToFit()
textField.frame.origin = CGPoint(x: 12, y: (height - textField.frame.height) / 2)
window.contentView?.addSubview(textField)

window.orderFrontRegardless()

print("config: \(config)")
print("collectionBehavior raw value: \(behavior.rawValue)")
print("screen frame: \(screen.frame)")
print("display ID: \(displayID)")
print("""

Now: make any app fullscreen on THAT display (a video, Safari, TextEdit — anything).
Look at the bottom edge of that display.
  magenta strip VISIBLE on the fullscreen Space  -> this config JOINS fullscreen Spaces
  magenta strip ABSENT                            -> this config STAYS OUT
Optional durable record: screencapture -x -D \(displayID) /tmp/probe-\(config).png
(screencapture may need a one-time Screen Recording grant for this terminal;
just looking at the display works and needs no permission.)
Ctrl-C when done.
""")

signal(SIGINT) { _ in exit(0) }
app.run()
