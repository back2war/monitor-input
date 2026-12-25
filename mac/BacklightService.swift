// Owns the keyboard connection on its own run-loop thread and publishes state to the UI.
// Status is event driven: no polling, so the keyboard's own idle fade-out is left alone.
import AppKit
import IOKit.hid
import os

private let log = Logger(subsystem: "com.user.monitor-input", category: "backlight")

final class BacklightModel: ObservableObject {
    enum Link: Equatable { case searching, noAccess, ready, failed(String) }
    @Published var link = Link.searching
    @Published var state: BacklightState?
    @Published var error: String?
}

final class BacklightService {
    let model: BacklightModel
    private let defaults: UserDefaults
    private var runLoop: CFRunLoop!
    // Everything below is touched on the worker thread only.
    private var manager: IOHIDManager?
    private var backlight: Backlight?
    private var waiting: IOHIDDevice?   // found, but Input Monitoring is not granted yet
    private var jobs: [() -> Void] = []
    private var busy = false
    private var refreshQueued = false
    private var appliedAsleep: Bool?
    private var known: BacklightState?   // last state read, ready for the instant "off"

    init(model: BacklightModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            // A far-future timer keeps the run loop alive while no device is connected.
            RunLoop.current.add(Timer(timeInterval: 1e9, repeats: true) { _ in }, forMode: .default)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "hidpp"
        thread.start()
        ready.wait()
    }

    /// Runs jobs strictly one after another: a call waits inside a nested run loop, so a job
    /// that arrives meanwhile is queued instead of starting in the middle of it.
    func perform(_ job: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            jobs.append(job)
            guard !busy else { return }
            busy = true
            while !jobs.isEmpty { jobs.removeFirst()() }
            busy = false
        }
        CFRunLoopWakeUp(runLoop)
    }

    private func publish(state: BacklightState) {
        known = state
        publish { $0.state = state; $0.error = nil }
    }

    private func publish(_ update: @escaping (BacklightModel) -> Void) {
        DispatchQueue.main.async { [model] in update(model) }
    }

    /// Starts watching for the keyboard; safe to call again after access was granted.
    /// Matching needs no permission, so without such a keyboard the user is never asked for one.
    func start() {
        perform { [self] in
            if let waiting { connect(waiting, attempt: 1) }
            guard manager == nil else { return }
            let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerSetDeviceMatching(manager, backlightDeviceMatch)
            IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
                let service = Unmanaged<BacklightService>.fromOpaque(context!).takeUnretainedValue()
                service.perform { service.connect(device, attempt: 1) }
            }, context)
            IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
                let service = Unmanaged<BacklightService>.fromOpaque(context!).takeUnretainedValue()
                service.perform {
                    service.backlight = nil
                    service.waiting = nil
                    service.known = nil
                    service.publish { $0.link = .searching; $0.state = nil }
                }
            }, context)
            IOHIDManagerScheduleWithRunLoop(manager, runLoop, CFRunLoopMode.defaultMode.rawValue)
            self.manager = manager
        }
    }

    private func connect(_ device: IOHIDDevice, attempt: Int) {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        guard access == kIOHIDAccessTypeGranted else {
            if access == kIOHIDAccessTypeUnknown { _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
            waiting = device
            return publish { $0.link = .noAccess }
        }
        waiting = nil
        do {
            let keyboard = try HIDPPKeyboard(device)
            var backlight = try Backlight(keyboard)
            backlight.defaults = defaults
            let index = backlight.index
            keyboard.onEvent = { [weak self] feature, event in
                if feature == index, event == 0 { self?.queueRefresh() }   // backlightInfoEvent
            }
            let state = try backlight.read()
            self.backlight = backlight
            publish { $0.link = .ready }
            publish(state: state)
        } catch {
            let text = "\(error)"
            publish { $0.link = .failed(text) }
            // Right after waking up the keyboard may not answer yet.
            guard attempt < 5 else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                perform { if self.backlight == nil { self.connect(device, attempt: attempt + 1) } }
            }
        }
    }

    private func queueRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [self] in
            perform { self.refreshQueued = false }
            refresh()
        }
    }

    func refresh() {
        perform { [self] in
            guard let backlight else { return }
            do {
                let state = try backlight.read()
                publish(state: state)
            } catch { report(error) }
        }
    }

    func apply(_ change: BacklightChange) {
        perform { [self] in
            guard let backlight else { return }
            do {
                let state = try backlight.apply(change)
                // The user's own switch wins over "turned off by the display".
                if case .enabled = change { defaults.removeObject(forKey: "offByDisplay") }
                publish(state: state)
            } catch { report(error); refreshAfterFailure() }
        }
    }

    private func report(_ error: Error) {
        let text = "\(error)"
        publish { $0.error = text }
    }

    private func refreshAfterFailure() {
        if let state = try? backlight?.read() { publish(state: state) }
    }

    /// Called with the current display state, repeatedly; touches the keyboard only on a change.
    /// "offByDisplay" survives a crash, so the backlight is turned back on at the next launch.
    func display(asleep: Bool) {
        perform { [self] in
            guard let backlight, appliedAsleep != asleep else { return }
            if asleep, let known {
                if !known.enabled { appliedAsleep = true; return }
                if backlight.postOff(from: known) {
                    defaults.set(true, forKey: "offByDisplay")
                    appliedAsleep = true
                    log.notice("display asleep: off sent")
                    // Only possible while the screen is not locked; otherwise checked after unlocking.
                    // The keyboard sometimes drops a request, so an "off" it missed is sent again.
                    if var state = try? backlight.read() {
                        if state.enabled { state = (try? backlight.apply(.enabled(false))) ?? state }
                        publish(state: state)
                    }
                    return
                }
                log.notice("display asleep: access already gone")
            }
            do {
                if asleep {
                    if try backlight.read().enabled {
                        defaults.set(true, forKey: "offByDisplay")
                        publish(state: try backlight.apply(.enabled(false)))
                    }
                } else if defaults.bool(forKey: "offByDisplay") {
                    let was = try backlight.read()
                    log.notice("display awake: keyboard was \(was.enabled ? "on" : "off", privacy: .public)")
                    publish(state: try backlight.apply(.enabled(true)))
                    defaults.removeObject(forKey: "offByDisplay")
                    log.notice("display awake: on again")
                }
                appliedAsleep = asleep
            } catch where known != nil {
                // Expected while the screen is locked; retried on unlock and by the timer.
            } catch { report(error) }
        }
    }
}

/// Follows display sleep. The wake notification can be missed, so the state is also re-read by a timer.
final class DisplayWatcher {
    private let service: BacklightService
    private var timer: Timer?
    private var refreshed = Date()
    private var sleepExpected = Date.distantPast   // until then an awake display is about to sleep

    init(service: BacklightService) {
        self.service = service
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.sleepExpected = .distantPast
            if UserDefaults.standard.bool(forKey: "followDisplay") { service.display(asleep: true) }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.check()
        }
        // The keyboard is reachable again only after unlocking, not when the display wakes.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in self?.check() }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.service.model.link == .noAccess { self.service.start() }
            check()
            // Rarely, so the prepared "off" does not carry settings changed elsewhere (Options+).
            if Date().timeIntervalSince(refreshed) > 600, CGDisplayIsAsleep(CGMainDisplayID()) == 0 {
                refreshed = Date()
                self.service.refresh()
            }
        }
        timer?.tolerance = 2
    }

    /// The app itself is about to put the display to sleep: switch off now, while the keyboard is
    /// still reachable, instead of racing the screen lock.
    func prepareForSleep() {
        guard UserDefaults.standard.bool(forKey: "followDisplay") else { return }
        sleepExpected = Date().addingTimeInterval(4)   // if the display stays on, the timer restores the backlight
        service.display(asleep: true)
    }

    func check() {
        guard Date() >= sleepExpected else { return }
        let follow = UserDefaults.standard.bool(forKey: "followDisplay")
        // With the option off, "awake" still restores a backlight this app had turned off.
        service.display(asleep: follow && CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }
}
