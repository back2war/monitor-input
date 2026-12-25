// Keyboard backlight in the menu bar app: a row in the input picker, menu items and a settings window.
import AppKit
import SwiftUI

func backlightStatusText(_ model: BacklightModel) -> String {
    switch model.link {
    case .searching: return "Keyboard not connected"
    case .noAccess: return "Needs Input Monitoring access"
    case .failed(let text): return text
    case .ready: break
    }
    switch model.state?.status {
    case 0: return "Off"
    case 1: return "Off: keyboard battery is low"
    case 2: return "On, automatic brightness"
    case 3: return "Not lit: the room is bright enough"
    case 4: return "On, brightness set with the keys"
    case 5: return "On, manual brightness"
    default: return "Unknown state"
    }
}

private func durationText(_ seconds: Int) -> String {
    if seconds < 60 { return "\(seconds) s" }
    if seconds < 3600 {
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
    }
    let minutes = seconds % 3600 / 60
    return "\(seconds / 3600) h" + (minutes > 0 ? " \(minutes) min" : "")
}

/// Shown in the input picker. Two single-line texts, so its height never changes while the popover is open.
struct BacklightRow: View {
    @ObservedObject var model: BacklightModel
    let controller: BacklightController

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Keyboard backlight")
                Text(model.error ?? backlightStatusText(model))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if model.link == .ready, let state = model.state {
                Toggle("Keyboard backlight", isOn: Binding(
                    get: { state.enabled }, set: { controller.service.apply(.enabled($0)) }
                ))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            Button { controller.showSettings() } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Backlight settings").accessibilityLabel("Backlight settings")
        }
    }
}

struct BacklightSettingsView: View {
    @ObservedObject var model: BacklightModel
    let service: BacklightService
    @AppStorage("followDisplay") private var followDisplay = false
    // Qualified: main.swift has its own State.
    @SwiftUI.State private var draftLevel: Double?

    var body: some View {
        Form {
            Section { header }
            if model.link == .noAccess { accessSection }
            if let state = model.state, model.link == .ready {
                Section("Backlight") { controls(state) }
                Section("Fade out after") {
                    duration("When the keyboard is not used", state.idleSeconds) { .idle($0) }
                    duration("While charging", state.poweredSeconds) { .powered($0) }
                }
            }
            Section("Display") {
                Toggle("Turn the backlight off with the display", isOn: $followDisplay)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: model.state?.enabled == true ? "light.max" : "light.min")
                .font(.title).frame(width: 36)
                .foregroundStyle(model.state?.enabled == true ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("MX Keys S").font(.headline)
                Text(backlightStatusText(model)).foregroundStyle(.secondary)
                if let error = model.error { Text(error).font(.callout).foregroundStyle(.red) }
            }
            Spacer()
            Button { service.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh").accessibilityLabel("Refresh")
                .disabled(model.link != .ready)
        }
    }

    private var accessSection: some View {
        Section {
            Text("Allow Monitor Input under Input Monitoring. The app does not read your keystrokes.")
            Button("Open System Settings") {
                NSWorkspace.shared.open(URL(string:
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
            }
        }
    }

    @ViewBuilder private func controls(_ state: BacklightState) -> some View {
        Toggle("Enabled", isOn: Binding(get: { state.enabled }, set: { service.apply(.enabled($0)) }))
        Picker("Brightness", selection: Binding(
            get: { state.manual },
            set: { service.apply($0 ? .level(max(1, state.level)) : .automatic) }
        )) {
            Text("Automatic").tag(false)
            Text("Manual").tag(true)
        }
        .pickerStyle(.segmented)
        .disabled(!state.enabled)
        if state.manual {
            // Written on release only: every write goes to the keyboard's permanent memory.
            Slider(value: Binding(get: { draftLevel ?? Double(max(1, state.level)) }, set: { draftLevel = $0 }),
                   in: 1...Double(state.maxLevel), step: 1) { Text("Level") } onEditingChanged: { editing in
                if !editing, let level = draftLevel { service.apply(.level(Int(level))); draftLevel = nil }
            }
            .disabled(!state.enabled)
        } else {
            LabeledContent("Current level", value: "\(state.level) of \(state.maxLevel)")
        }
    }

    private func duration(_ title: String, _ current: Int,
                          _ change: @escaping (Int) -> BacklightChange) -> some View {
        let options = Set([5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600, 7200, current]).sorted()
        return Picker(title, selection: Binding(get: { current }, set: { service.apply(change($0)) })) {
            ForEach(options, id: \.self) { Text(durationText($0)).tag($0) }
        }
    }
}

/// Everything the menu bar app needs from the backlight. Main thread only.
final class BacklightController: NSObject {
    let model = BacklightModel()
    private(set) lazy var service = BacklightService(model: model)
    private var watcher: DisplayWatcher?
    private var window: NSWindow?
    private lazy var toggleItem = makeItem("Keyboard backlight", #selector(toggle))
    private lazy var settingsItem = makeItem("Backlight settings…", #selector(showSettings))

    func start() {
        service.start()
        watcher = DisplayWatcher(service: service)
    }

    /// Picks up access granted meanwhile and changes made elsewhere (Options+).
    func refresh() {
        service.start()
        service.refresh()
    }

    func prepareForSleep() { watcher?.prepareForSleep() }

    /// Row for the input picker, or nil when there is no supported keyboard.
    func makeRow() -> NSView? {
        guard model.link != .searching else { return nil }
        return NSHostingView(rootView: BacklightRow(model: model, controller: self))
    }

    func addItems(to menu: NSMenu) {
        [toggleItem, settingsItem].forEach { $0.menu?.removeItem($0); menu.addItem($0) }
    }

    /// Called right before the menu opens.
    func updateItems() {
        toggleItem.isHidden = model.link != .ready
        toggleItem.state = model.state?.enabled == true ? .on : .off
        settingsItem.isHidden = model.link == .searching
    }

    @objc private func toggle() {
        if let state = model.state { service.apply(.enabled(!state.enabled)) }
    }

    @objc func showSettings() {
        if window == nil {
            let host = NSHostingController(rootView: BacklightSettingsView(model: model, service: service))
            host.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: host)
            window.title = "Keyboard backlight"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.collectionBehavior = .moveToActiveSpace
            window.center()
            self.window = window
        }
        refresh()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }
}
