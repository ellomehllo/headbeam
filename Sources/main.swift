import AppKit
import SwiftUI
import Carbon.HIToolbox

if CommandLine.arguments.contains("--selftest") {
    exit(SelfTest.run() ? 0 : 1)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let engine = PointerEngine()
    lazy var calibrator = Calibrator(engine: engine)
    var overlay: OverlayController?
    var panel: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Let the trackpad keep working while the pointer is being warped.
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0

        overlay = OverlayController(engine: engine, calibrator: calibrator)
        engine.simulatedGaze = { [weak self] in
            guard let c = self?.calibrator, c.running else { return nil }
            return c.ring
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "HeadPointer"
        window.contentView = NSHostingView(rootView: ControlPanel(engine: engine, calibrator: calibrator))
        window.center()
        window.setFrameAutosaveName("HeadPointerPanel")
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        panel = window
        buildMenu()

        HotKeys.register(keyCode: kVK_ANSI_C, id: 1) { [weak self] in self?.engine.recenter() }
        HotKeys.register(keyCode: kVK_ANSI_P, id: 2) { [weak self] in self?.engine.paused.toggle() }
        HotKeys.register(keyCode: kVK_ANSI_M, id: 3) { [weak self] in self?.engine.driveCursor.toggle() }

        // --demo runs on synthetic motion and doesn't touch the AirPods (or ask
        // for permission) until you switch the simulation off.
        if CommandLine.arguments.contains("--demo") { engine.simulate = true } else { engine.start() }
        if CommandLine.arguments.contains("--tune") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.calibrator.start() }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // The overlay window never closes, so quit explicitly when the panel does.
    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit HeadPointer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
