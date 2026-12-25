// monitor-input backlight <command>
//   status | off | on       read or switch the backlight
//   selftest                exercise every setting and the display logic, then restore
//   snapshot <dir>          render the picker row and the settings window with the live state
// macOS judges Input Monitoring by the app that starts the process, so run it through the bundle:
//   open -n -W --stdout /dev/stdout MonitorInput.app --args backlight status
import AppKit
import IOKit.hid
import SwiftUI

func runBacklightCommand(_ args: [String]) throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    switch args.first {
    case nil, "status": try withBacklight { show(try $0.read()) }
    case "off": try withBacklight { show(try $0.apply(.enabled(false))) }
    case "on": try withBacklight { show(try $0.apply(.enabled(true))) }
    case "selftest": try selftest()
    case "snapshot" where args.count == 2: try snapshot(to: args[1])
    default: usage(); exit(2)
    }
}

private func withBacklight(_ body: (Backlight) throws -> Void) throws {
    guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
        throw MonitorError("Input Monitoring is not granted")
    }
    try body(Backlight(HIDPPKeyboard(HIDPPKeyboard.find())))
}

private func show(_ state: BacklightState) {
    print("enabled: \(state.enabled), mode: \(state.mode), status: \(state.status),",
          "level: \(state.level)/\(state.maxLevel), idle: \(state.idleSeconds) s, powered: \(state.poweredSeconds) s")
    print("raw config:", hex(state.config))
}

/// Spins the main run loop until the condition holds.
private func wait(_ what: String, _ done: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(8)
    while !done() {
        guard Date() < deadline else { throw MonitorError("timeout: \(what)") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    print("ok:", what)
}

private func selftest() throws {
    let suite = "com.user.monitor-input.selftest"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = BacklightModel(), service = BacklightService(model: model, defaults: defaults)
    service.start()
    try wait("connected") { model.link == .ready && model.state != nil }
    let original = model.state!
    show(original)
    guard original.enabled, original.mode == 1 else {
        throw MonitorError("selftest needs the backlight on and automatic, so it can restore it")
    }
    let result = Result {
        service.apply(.idle(60)); try wait("idle 60 s") { model.state?.idleSeconds == 60 }
        service.apply(.powered(120)); try wait("powered 120 s") { model.state?.poweredSeconds == 120 }
        service.apply(.level(5)); try wait("manual level 5") { model.state?.manual == true && model.state?.level == 5 }
        service.display(asleep: true); try wait("display asleep: off") { model.state?.enabled == false }
        service.display(asleep: false)
        try wait("display awake: on, level 5 kept") { model.state?.enabled == true && model.state?.level == 5 }
        service.apply(.enabled(false)); try wait("switched off by the user") { model.state?.enabled == false }
        service.display(asleep: true); service.display(asleep: false); service.refresh()
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        try wait("display cycle leaves the user's off alone") { model.state?.enabled == false }
        guard model.error == nil else { throw MonitorError(model.error!) }
    }
    service.apply(.enabled(true)); service.apply(.automatic)
    service.apply(.idle(original.idleSeconds)); service.apply(.powered(original.poweredSeconds))
    let restored = Result { try wait("restored") {
        guard let now = model.state else { return false }
        return now.enabled && now.mode == 1 && now.config[6...] == original.config[6...]
    } }
    show(model.state!)
    try result.get(); try restored.get()
}

private func snapshot(to directory: String) throws {
    _ = NSApplication.shared
    let controller = BacklightController()
    controller.service.start()
    try wait("keyboard found") { controller.model.link == .noAccess || controller.model.state != nil }
    let picker = InputPicker(getSelector: { "auto" })
    picker.extraRow = { controller.makeRow() }
    picker.render(InputPicker.Snapshot(name: "PG32UQ", current: 0x11, inputs: [0x0F, 0x11, 0x12]))
    let settings = NSHostingController(
        rootView: BacklightSettingsView(model: controller.model, service: controller.service))
    for (name, content) in [("picker", picker.popover.contentViewController!), ("settings", settings)] {
        let window = NSWindow(contentViewController: content)
        if name == "picker" { window.setContentSize(picker.popover.contentSize) }
        window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let view = window.contentView!
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.effectiveAppearance.performAsCurrentDrawingAppearance {   // the window draws the background, not the view
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }
}
