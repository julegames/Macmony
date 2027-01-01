import AppKit

/// Keeps the brightness of the Mac's display and HarmonyOS's slider together.
/// macOS has no public call for it, so this uses the one behind the brightness keys.
/// Displays that macOS cannot dim are left alone.
@MainActor final class Brightness {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias Can = @convention(c) (CGDirectDisplayID) -> Bool
    private static let calls: (get: Get, set: Set, can: Can)? = {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let get = dlsym(lib, "DisplayServicesGetBrightness"),
              let set = dlsym(lib, "DisplayServicesSetBrightness"),
              let can = dlsym(lib, "DisplayServicesCanChangeBrightness") else { return nil }
        return (unsafeBitCast(get, to: Get.self), unsafeBitCast(set, to: Set.self), unsafeBitCast(can, to: Can.self))
    }()

    /// HarmonyOS's slider is at p when its level is 255 * p^1.78. The Mac's goes from 0 to 1.
    nonisolated static func level(_ mac: Float) -> Int { max(1, min(255, Int((255 * pow(max(0, mac), 1.78)).rounded()))) }
    nonisolated static func mac(_ level: Int) -> Float { pow(Float(max(1, min(255, level))) / 255, 1 / 1.78) }

    private let send: (Int) -> Void
    /// The brightness of the display in use, or nil when it is not ours to follow.
    var read: () -> Float? = { Brightness.display.flatMap(Brightness.measure) }
    var write: (Float) -> Void = { value in
        if let id = Brightness.display { _ = Brightness.calls?.set(id, value) }
    }
    private var timer: Timer?
    private var guest: Int?             // HarmonyOS's latest level
    private var goal: (level: Int, until: TimeInterval)?   // sent to HarmonyOS, which gets there in steps
    private var last: Float = -1        // the Mac's brightness when last looked at
    private var asleep = false

    init(send: @escaping (Int) -> Void) {
        self.send = send
        // Brightness keys, Control Center and the light sensor all end up in this value.
        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func close() { timer?.invalidate(); timer = nil }

    private static var display: CGDirectDisplayID? {
        // While another app is in front, its brightness is none of HarmonyOS's business.
        guard NSApp.isActive, let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let id = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              calls?.can(id) == true else { return nil }
        return id
    }

    private static func measure(_ id: CGDirectDisplayID) -> Float? {
        var value: Float = -1
        guard let calls, calls.get(id, &value) == 0, value >= 0 else { return nil }
        return value
    }

    /// The Mac decides, at the start and whenever its own brightness changes.
    private func look() {
        guard !asleep, let now = read() else { last = -1; return }
        defer { last = now }
        // Wait until a change of the Mac's has come to rest.
        guard abs(now - last) < 0.002 else { return }
        let want = Self.level(now), time = ProcessInfo.processInfo.systemUptime
        if let goal, time < goal.until { return }
        // So small a difference cannot be seen, and rounding must not make the two chase each other.
        if let guest, abs(Self.mac(guest) - max(now, Self.mac(1))) < 0.012 { return }
        goal = (want, time + 2)
        send(want)
    }

    /// HarmonyOS's slider, its brightness keys or an app.
    func changed(_ level: Int) {
        guest = level
        // Zero is the screen going off, which is not for the Mac to follow.
        guard level > 0, !asleep else { return }
        let time = ProcessInfo.processInfo.systemUptime
        if let goal {
            if level == goal.level { self.goal = nil; return }
            if time < goal.until { return }
            self.goal = nil
        } else if last < 0 { return }  // the Mac has not told its own yet
        guard let now = read() else { return }
        let want = Self.mac(level)
        if abs(want - now) < 0.004 { return }
        write(want)
        last = want
    }

    func sleeping(_ now: Bool) { asleep = now; goal = nil }
}
