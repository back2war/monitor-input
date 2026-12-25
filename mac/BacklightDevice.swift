// HID++ 2.0 access to the MX Keys S backlight (feature 0x1982, version 3).
import Foundation
import IOKit.hid

let backlightDeviceMatch = [kIOHIDVendorIDKey: 0x046D, kIOHIDProductIDKey: 0xB378] as CFDictionary
private let longReport: UInt8 = 0x11      // 20-byte HID++ report
private let directDevice: UInt8 = 0xFF    // device index of a Bluetooth-direct device
private let softwareID: UInt8 = 0x0B      // tags our requests, so replies to Options+ are ignored

func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }

/// One non-exclusive connection. Must be created, used and released on a single run-loop thread.
final class HIDPPKeyboard {
    private let device: IOHIDDevice
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    private let runLoop = CFRunLoopGetCurrent()!
    private var request: (feature: UInt8, function: UInt8)?
    private var reply: Result<[UInt8], MonitorError>?
    private(set) var retries = 0
    /// Unsolicited HID++ event: (feature index, event id).
    var onEvent: ((UInt8, UInt8) -> Void)?

    static func find() throws -> IOHIDDevice {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, backlightDeviceMatch)
        guard let found = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>)?.first else {
            throw MonitorError("Keyboard not found")
        }
        return found
    }

    init(_ found: IOHIDDevice) throws {
        // Own handle: the IOHIDManager that found the device keeps its own scheduling.
        guard let own = IOHIDDeviceCreate(kCFAllocatorDefault, IOHIDDeviceGetService(found)) else {
            throw MonitorError("Keyboard is not available")
        }
        device = own
        let opened = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            buffer.deallocate()
            throw MonitorError("Cannot open the keyboard (0x\(String(UInt32(bitPattern: opened), radix: 16)))")
        }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 256, { context, _, _, _, id, bytes, length in
            // Drop everything but HID++ reports, so keystrokes are never looked at.
            guard id == UInt32(longReport), let context else { return }
            var data = Array(UnsafeBufferPointer(start: bytes, count: length))
            if data.first == longReport { data.removeFirst() }
            Unmanaged<HIDPPKeyboard>.fromOpaque(context).takeUnretainedValue().receive(data)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
    }

    deinit {
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 256, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        buffer.deallocate()
    }

    // data: [device, feature index, function << 4 | software id, 16 payload bytes]
    private func receive(_ data: [UInt8]) {
        guard data.count >= 5, data[0] == directDevice else { return }
        if data[1] != 0xFF, data[2] & 0x0F == 0 { onEvent?(data[1], data[2] >> 4); return }
        guard let request else { return }
        let tag = request.function << 4 | softwareID
        if data[1] == request.feature, data[2] == tag {
            reply = .success(Array(data[3...]))
        } else if data[1] == 0xFF, data[2] == request.feature, data[3] == tag {
            reply = .failure(MonitorError("HID++ error \(data[4])"))
        }
    }

    // The keyboard sometimes drops a request; every request here is safe to repeat.
    func call(_ feature: UInt8, _ function: UInt8, _ args: [UInt8] = []) throws -> [UInt8] {
        for attempt in 0..<5 {
            if attempt > 0 { retries += 1 }
            if let payload = try send(feature, function, args) { return payload }
        }
        throw MonitorError("The keyboard does not answer")
    }

    /// Sends without waiting for the reply; false when macOS refuses access (screen locked).
    func post(_ feature: UInt8, _ function: UInt8, _ args: [UInt8]) -> Bool {
        var report = [longReport, directDevice, feature, function << 4 | softwareID] + args
        report += [UInt8](repeating: 0, count: 20 - report.count)
        return IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(longReport),
                                    report, report.count) == kIOReturnSuccess
    }

    private func send(_ feature: UInt8, _ function: UInt8, _ args: [UInt8]) throws -> [UInt8]? {
        var report = [longReport, directDevice, feature, function << 4 | softwareID] + args
        report += [UInt8](repeating: 0, count: 20 - report.count)
        request = (feature, function)
        reply = nil
        defer { request = nil }
        let sent = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(longReport), report, report.count)
        guard sent == kIOReturnSuccess else { throw MonitorError("Cannot send the request") }
        let deadline = Date().addingTimeInterval(0.6)
        while reply == nil, Date() < deadline { CFRunLoopRunInMode(.defaultMode, 0.05, true) }
        guard let reply else { return nil }
        let payload = try reply.get()
        guard payload.count >= 14 else { throw MonitorError("Incomplete reply from the keyboard") }
        return payload
    }
}

struct BacklightState: Equatable {
    var config: [UInt8]   // getBacklightConfig
    var info: [UInt8]     // getBacklightInfo

    var enabled: Bool { config[0] & 1 != 0 }
    var mode: UInt8 { config[1] >> 3 & 3 }       // 1 automatic, 2 temporary manual, 3 permanent manual
    var manual: Bool { mode == 3 }
    var level: Int { Int(info[1]) }
    var maxLevel: Int { max(1, Int(info[0]) - 1) }
    var status: UInt8 { info[2] }
    private func seconds(_ i: Int) -> Int { (Int(config[i]) | Int(config[i + 1]) << 8) * 5 }
    var idleSeconds: Int { seconds(6) }
    var poweredSeconds: Int { seconds(10) }
}

enum BacklightChange {
    case enabled(Bool), automatic, level(Int), idle(Int), powered(Int)
}

struct Backlight {
    let keyboard: HIDPPKeyboard
    let index: UInt8
    var defaults = UserDefaults.standard

    init(_ keyboard: HIDPPKeyboard) throws {
        self.keyboard = keyboard
        let root = try keyboard.call(0, 0, [0x19, 0x82])   // IRoot.getFeature(0x1982)
        guard root[0] != 0 else { throw MonitorError("The keyboard has no backlight control") }
        // The byte layout here was only checked for version 3.
        guard root[2] == 3 else { throw MonitorError("Unknown backlight version: \(root[2])") }
        index = root[0]
    }

    func read() throws -> BacklightState {
        BacklightState(config: try keyboard.call(index, 0), info: try keyboard.call(index, 2))
    }

    // enabled, options + mode, effect (0xff = keep), level, four fade-out durations
    private func request(_ c: [UInt8]) -> [UInt8] { [c[0], c[1], 0xFF, c[5]] + c[6..<14] }

    /// Turns the backlight off in a single write built from an already known state.
    /// Reading first takes about 0.5 s, and access is gone some 90 ms after the display sleeps
    /// when the screen locks immediately.
    func postOff(from state: BacklightState) -> Bool {
        var want = state.config
        want[0] = 0
        if state.mode == 2 { want[1] = want[1] & ~0x18 | 0x08 }
        if state.manual { defaults.set(Int(state.config[5]), forKey: "manualLevel") }
        return keyboard.post(index, 1, request(want))
    }

    /// Writes one change, everything else as read, and verifies it by reading back.
    /// The write is persistent (keyboard memory), so an unchanged value is not written.
    @discardableResult
    func apply(_ change: BacklightChange) throws -> BacklightState {
        let before = try keyboard.call(index, 0)
        var want = before
        // Temporary manual (2) is set by the keyboard's own keys and cannot be written: use automatic.
        if want[1] >> 3 & 3 == 2 { want[1] = want[1] & ~0x18 | 0x08 }
        func put(_ seconds: Int, at i: Int) {
            let units = min(max(seconds / 5, 1), 0x05A0)
            want[i] = UInt8(units & 0xFF); want[i + 1] = UInt8(units >> 8)
        }
        let isManual = want[1] >> 3 & 3 == 3
        switch change {
        case .enabled(let on):
            want[0] = on ? 1 : 0
            // The level byte is live: 0 while off. In manual mode it is the user's setting, so keep it.
            if isManual, !on, before[0] & 1 != 0 { defaults.set(Int(before[5]), forKey: "manualLevel") }
            if isManual, on, before[0] & 1 == 0, let saved = defaults.object(forKey: "manualLevel") as? Int {
                want[5] = UInt8(clamping: saved)
            }
        case .automatic: want[1] = want[1] & ~0x18 | 0x08
        case .level(let level): want[1] |= 0x18; want[5] = UInt8(clamping: level)
        case .idle(let s): put(s, at: 6); put(s, at: 8)   // hands out and hands in, as Options+ does
        case .powered(let s): put(s, at: 10)
        }
        if want != before {
            _ = try keyboard.call(index, 1, request(want))
        }
        let after = try read()
        var expected = want
        // The level follows the sensor in automatic mode and reads 0 while off.
        if !(after.manual && after.enabled) { expected[5] = after.config[5] }
        guard after.config == expected else {
            throw MonitorError("The keyboard did not accept the change")
        }
        return after
    }
}
