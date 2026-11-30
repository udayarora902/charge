// Charge: battery charge limiter for Apple Silicon MacBooks, in the menu bar.
//
// How limits are enforced on current firmware (macOS 27 removed the old CHTE/CH0B charge-inhibit SMC keys):
// - 80/85/90/95/100 %: macOS's own Manual Charge Limit (PowerUI). Holds the level on AC, no drain, no root,
//   and keeps working while the Mac sleeps or this app isn't running.
// - Below 80 %, Discharge, Heat protection, Calibration: the root helper stops drawing from the charger
//   (SMC CHIE) for short leases that this app renews, so a crash or sleep can never strand the Mac on battery.
// Everything is event-driven: battery notifications from IOKit, no polling except while the menu is open.
//
// Pieces: this file (UI, policy, CLI); shim.m (PowerUI, SMC sensor reads, helper socket; C API in shim.h);
// helper.c (root daemon, the only code that writes SMC keys). The app sends the helper one text command
// per connection over /var/run/local.charge.helper.sock and gets back "ok" or "err".
// Built by build.sh: shim.m is compiled with clang and linked in through `swiftc -import-objc-header shim.h`.
import AppKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - settings

let supportDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Charge")
let configURL = supportDir.appendingPathComponent("config.json")
let nativeLimits = [80, 85, 90, 95, 100]  // what macOS's own charge limit accepts
let limitOptions = [50, 60, 70, 75] + nativeLimits

/// User settings, stored as JSON in ~/Library/Application Support/Charge/config.json.
/// Missing or mistyped keys keep the defaults below, so an old or hand-edited file still loads.
struct Settings {
    var limit = 80
    var sailing = 5             // % the battery may drop below a sub-80 % limit before charging again
    var heatLimit = 0           // °C; stop charging above this (0 = off)
    var magsafe = 0             // 0 system, 1 off, 3 green, 4 orange
    var preventSleep = true     // keep the Mac awake while discharging/calibrating so it isn't left half-way
    var showPercent = true
    var iconPath = ""            // custom menu-bar image chosen by the user; empty = built-in mascot
    var calibration = 0         // Calibration.Phase raw value, persisted so it survives restarts
    // Unix time at which the calibration 100 % hold ends; saved with the phase so a restart resumes it.
    var calibrationHoldUntil = 0.0

    init() {
        guard let data = try? Data(contentsOf: configURL),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        limit = d["limit"] as? Int ?? limit
        sailing = d["sailing"] as? Int ?? sailing
        heatLimit = d["heatLimit"] as? Int ?? heatLimit
        magsafe = d["magsafe"] as? Int ?? magsafe
        preventSleep = d["preventSleep"] as? Bool ?? preventSleep
        showPercent = d["showPercent"] as? Bool ?? showPercent
        iconPath = d["iconPath"] as? String ?? iconPath
        calibration = d["calibration"] as? Int ?? calibration
        calibrationHoldUntil = d["calibrationHoldUntil"] as? Double ?? calibrationHoldUntil
    }

    /// Writes every key back, pretty-printed and sorted so the file stays readable.
    func save() {
        let d: [String: Any] = ["limit": limit, "sailing": sailing,
                                "heatLimit": heatLimit, "magsafe": magsafe, "preventSleep": preventSleep,
                                "showPercent": showPercent, "iconPath": iconPath, "calibration": calibration,
                                "calibrationHoldUntil": calibrationHoldUntil]
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]).write(to: configURL)
    }
}

/// Calibration phases in order: off -> chargeFull -> holdFull (1 h) -> dischargeLow (to 15 %) -> rechargeFull -> off.
/// Stored in the config as its raw Int, so a restart continues the same phase.
enum Calibration: Int { case off, chargeFull, holdFull, dischargeLow, rechargeFull }

// MARK: - battery readings

/// One snapshot of the battery. Percent, cycles, plug and charging state come from the AppleSmartBattery
/// registry entry; watts and temperature come from SMC sensor keys (read-only, no root needed).
struct Battery {
    var percent = 0, health = 0, cycles = 0, minutesLeft = -1
    var charging = false, pluggedIn = false
    var temperature = Double.nan, batteryWatts = 0.0, adapterWatts = Double.nan, systemWatts = Double.nan

    /// `withPower` also reads charger (PDTR) and system (PSTR) watts; only the menu header and `status` need them.
    static func read(withPower: Bool = false) -> Battery {
        var b = Battery()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let p = props?.takeRetainedValue() as? [String: Any] else { return b }
        func int(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
        b.percent = int(p, "CurrentCapacity")
        b.cycles = int(p, "CycleCount")
        b.charging = p["IsCharging"] as? Bool ?? false
        b.pluggedIn = p["ExternalConnected"] as? Bool ?? false
        // Treat 0 and 65535 (or more) as "no estimate".
        let left = int(p, b.charging ? "AvgTimeToFull" : "AvgTimeToEmpty")
        b.minutesLeft = left > 0 && left < 65535 ? left : -1
        // Live battery current/voltage from the SMC; the registry's InstantAmperage lags 30-60 s (measured).
        var mA: Int32 = 0, mV: Int32 = 0
        if smc_int("B0AC", &mA) == 1 && smc_int("B0AV", &mV) == 1 {
            b.batteryWatts = Double(mA) * Double(mV) / 1e6
        } else {  // signed current comes back as a bit pattern in an unsigned number
            b.batteryWatts = Double((p["InstantAmperage"] as? NSNumber)?.int64Value ?? 0) * Double(int(p, "Voltage")) / 1e6
        }
        // Health fallback: full-charge capacity vs design capacity, used until the system_profiler value arrives.
        let data = p["BatteryData"] as? [String: Any] ?? [:]
        let design = int(data, "DesignCapacity")
        if design > 0 { b.health = min(100, int(data, "NominalChargeCapacity") * 100 / design) }  // fallback only
        if let apple = AppleHealth.percent { b.health = apple }
        // TB0T: battery temperature in °C; NaN when the key can't be read.
        b.temperature = smc_float("TB0T")
        if withPower {
            b.adapterWatts = smc_float("PDTR")
            b.systemWatts = smc_float("PSTR")
        }
        return b
    }
}

/// The "Maximum Capacity" System Settings shows. macOS only exposes it through system_profiler (the IOKit call
/// behind it needs an Apple entitlement), so read it in the background at most once a day and cache it.
/// The raw capacity numbers in the battery registry swing several % with temperature and charge level.
enum AppleHealth {
    static var percent: Int?
    static var fetched = Date.distantPast

    /// Starts a background fetch if the cached value is more than a day old; the result is stored on the main queue.
    static func refresh() {
        guard Date().timeIntervalSince(fetched) > 86400 else { return }
        fetched = Date()
        DispatchQueue.global(qos: .utility).async {
            if let value = fetch() { DispatchQueue.main.async { percent = value } }
        }
    }

    /// Runs `system_profiler SPPowerDataType -json` and keeps the digits of the Maximum Capacity field. Blocking.
    static func fetch() -> Int? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        p.arguments = ["SPPowerDataType", "-json"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        for e in (json?["SPPowerDataType"] as? [[String: Any]]) ?? [] {
            if let info = e["sppower_battery_health_info"] as? [String: Any],
               let text = info["sppower_battery_health_maximum_capacity"] as? String {
                return Int(text.filter(\.isNumber))
            }
        }
        return nil
    }
}

// MARK: - menu bar mascot

/// Charge's menu-bar mascot: a little round buddy whose body fills up with the battery level.
/// Orange fill means the battery is above the limit; the antenna tip turns yellow while charging.
func buddyImage(percent: Int, charging: Bool, overLimit: Bool) -> NSImage {
    NSImage(size: NSSize(width: 16, height: 18), flipped: false) { _ in
        let body = NSRect(x: 1, y: 0.5, width: 14, height: 13)
        let shape = NSBezierPath(roundedRect: body, xRadius: 5.5, yRadius: 5.5)
        NSColor(white: 0.55, alpha: 0.35).setFill()
        shape.fill()
        // Charge level fills the body from the bottom.
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        (overLimit ? NSColor.systemOrange : NSColor.systemGreen).setFill()
        NSRect(x: body.minX, y: body.minY, width: body.width, height: body.height * CGFloat(min(100, max(0, percent))) / 100).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.labelColor.withAlphaComponent(0.85).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        // Face.
        NSColor.labelColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: 4.6, y: 7.4, width: 2.2, height: 2.6)).fill()
        NSBezierPath(ovalIn: NSRect(x: 9.2, y: 7.4, width: 2.2, height: 2.6)).fill()
        let smile = NSBezierPath()
        smile.appendArc(withCenter: NSPoint(x: 8, y: 5.6), radius: 2.2, startAngle: 200, endAngle: 340)
        smile.lineWidth = 1
        NSColor.labelColor.setStroke()
        smile.stroke()
        // Antenna; the tip lights up while charging.
        let stalk = NSBezierPath()
        stalk.move(to: NSPoint(x: 8, y: 13.5))
        stalk.line(to: NSPoint(x: 8, y: 15.6))
        stalk.lineWidth = 1
        stalk.stroke()
        (charging ? NSColor.systemYellow : NSColor.labelColor).setFill()
        NSBezierPath(ovalIn: NSRect(x: 6.5, y: 15, width: 3, height: 3)).fill()
        return true
    }
}

// MARK: - menu header

/// Big charge %, a bar with the limit marked, power flow and health. Plain AppKit drawing: no SwiftUI runtime.
final class HeaderView: NSView {
    let percent = NSTextField(labelWithString: "")
    let status = NSTextField(labelWithString: "")
    let flow = NSTextField(labelWithString: "")
    let health = NSTextField(labelWithString: "")
    var level = 0.0, limit = 1.0, charging = false

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 122))
        percent.font = .monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        for f in [flow, health] {
            f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            f.textColor = .secondaryLabelColor
        }
        let rows: [(NSTextField, CGFloat, CGFloat)] = [(percent, 80, 34), (status, 62, 16), (flow, 24, 16), (health, 7, 16)]
        for (field, y, h) in rows {
            field.frame = NSRect(x: 16, y: y, width: 268, height: h)
            field.lineBreakMode = .byTruncatingTail
            addSubview(field)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Fills the labels from a battery snapshot. Battery watts are signed (+ charging, − discharging);
    /// anything under 0.3 W either way is shown as idle.
    func show(_ b: Battery, limit: Int, status text: String) {
        level = Double(b.percent) / 100
        self.limit = Double(limit) / 100
        charging = b.charging
        percent.stringValue = "\(b.percent)%"
        status.stringValue = text
        let line = NSMutableAttributedString()
        func add(_ symbol: String, _ value: String) {
            let a = NSTextAttachment()
            a.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
            if line.length > 0 { line.append(NSAttributedString(string: "    ")) }
            line.append(NSAttributedString(attachment: a))
            line.append(NSAttributedString(string: " " + value))
        }
        if b.pluggedIn && !b.adapterWatts.isNaN { add("powerplug", String(format: "%.1f W", max(0, b.adapterWatts))) }
        if !b.systemWatts.isNaN { add("laptopcomputer", String(format: "%.1f W", b.systemWatts)) }
        let w = b.batteryWatts
        add(w > 0.3 ? "battery.100percent.bolt" : "battery.75percent",
            abs(w) < 0.3 ? "idle" : String(format: "%@%.1f W", w > 0 ? "+" : "−", abs(w)))
        line.addAttributes([.font: flow.font!, .foregroundColor: NSColor.secondaryLabelColor], range: NSRange(location: 0, length: line.length))
        flow.attributedStringValue = line
        health.stringValue = String(format: "Health %d%%  ·  %d cycles  ·  %.0f °C", b.health, b.cycles, b.temperature)
        needsDisplay = true
    }

    /// Draws the charge bar (orange above the limit, green while charging, grey otherwise) with a tick at the limit.
    override func draw(_ dirty: NSRect) {
        let track = NSRect(x: 16, y: 48, width: 268, height: 7)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: 3.5, yRadius: 3.5).fill()
        var fill = track
        fill.size.width = max(7, track.width * level)
        (level > limit + 0.01 ? NSColor.systemOrange : charging ? NSColor.systemGreen : NSColor.labelColor.withAlphaComponent(0.55)).setFill()
        NSBezierPath(roundedRect: fill, xRadius: 3.5, yRadius: 3.5).fill()
        if limit < 1 {  // limit marker
            let x = (track.minX + track.width * limit).rounded()
            NSColor.labelColor.setFill()
            NSRect(x: x - 1, y: track.minY - 3, width: 2, height: track.height + 6).fill()
        }
    }
}

// MARK: - app

/// The menu bar app: owns the settings, reacts to battery events, decides whether the charger should be held
/// off, and builds the menu on demand. The single instance is the global `app` created at the end of this file.
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var cfg = Settings()
    var battery = Battery()
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    var liveTimer: Timer?     // only while the menu is actually on screen
    let header = HeaderView()
    var leaseTimer: Timer?    // only while the charger is held off
    var holdTimer: Timer?     // only during the calibration 100 % hold
    var ledTimer: Timer?      // only while a non-automatic MagSafe light is chosen
    var adapterHeld = false   // charger currently held off by us
    var heatPaused = false
    var sailingDown = false   // sub-80 % limit: draining from the limit to limit - sailing
    var topUp = false         // one-off charge to 100 %, ends when unplugged
    var sleepAssertion: IOPMAssertionID = 0
    var appliedLimit = -1, appliedLED = -1
    var wasPluggedIn: Bool?
    /// missing = no launchd plist, outdated = installed binary differs from the bundled one, current = identical.
    enum HelperState { case missing, outdated, current }
    /// Compares the installed helper with the one bundled in this app, so an app update can offer a helper update.
    var helperState: HelperState {
        guard FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/local.charge.helper.plist") else { return .missing }
        let bundled = Bundle.main.path(forResource: "local.charge.helper", ofType: nil).flatMap { FileManager.default.contents(atPath: $0) }
        let installed = FileManager.default.contents(atPath: "/Library/PrivilegedHelperTools/local.charge.helper")
        return bundled == nil || bundled == installed ? .current : .outdated
    }

    /// Low Power Mode per power source, as (on charger, on battery). Read from pmset; setting it goes through the helper.
    func lowPowerModes() -> (Bool, Bool) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g", "custom"]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return (false, false) }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // `pmset -g custom` prints one section per power source (headers starting with AC / Battery);
        // look for `lowpowermode 1` in each.
        var ac = false, battery = false, section = ""
        for line in out.split(separator: "\n") {
            if line.hasSuffix(":") { section = String(line) }
            if line.contains("lowpowermode") && line.hasSuffix("1") {
                if section.hasPrefix("AC") { ac = true } else if section.hasPrefix("Battery") { battery = true }
            }
        }
        return (ac, battery)
    }
    /// Status line for the menu header; also carries errors such as a failed macOS limit change.
    var reason = ""

    /// Sets up the status item and every event source, resumes an interrupted calibration hold,
    /// then applies the policy once.
    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        menu.delegate = self
        statusItem.menu = menu
        // Live readouts only while the menu is really on screen. (menuWillOpen also fires for off-screen
        // pre-rendering without a matching menuDidClose, which would leave a timer running forever.)
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: menu, queue: .main) { _ in
            app.liveTimer?.invalidate()
            app.liveTimer = Timer(timeInterval: 2, repeats: true) { _ in app.refreshHeader() }
            RunLoop.main.add(app.liveTimer!, forMode: .common)
        }
        nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: menu, queue: .main) { _ in
            app.liveTimer?.invalidate()
            app.liveTimer = nil
        }

        // Battery changes (percent, plug, charging state) drive everything. No polling.
        let source = IOPSNotificationCreateRunLoopSource({ _ in app.update() }, nil).takeRetainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        // Before sleep, give the charger back (the lease would expire anyway); after wake, re-evaluate.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in app.releaseCharger() }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in app.update() }
        // CLI commands from a second copy of the executable arrive as a distributed notification.
        DistributedNotificationCenter.default().addObserver(forName: .init("local.charge.command"), object: nil,
                                                            queue: .main) { n in app.command(n.object as? String ?? "") }
        if Calibration(rawValue: cfg.calibration) == .holdFull { scheduleHoldEnd() }
        AppleHealth.refresh()
        update()
    }

    /// On quit: charger back on and the MagSafe light handed back to macOS.
    func applicationWillTerminate(_ n: Notification) {
        releaseCharger()
        if appliedLED > 0 { _ = helper_send("led 0") }  // hand the MagSafe light back to macOS
        // The macOS charge limit deliberately stays: it keeps protecting the battery without this app.
    }

    // MARK: policy

    /// Re-evaluates everything. Called on every battery event, setting change and wake.
    /// Re-sends the chosen MagSafe light if the hardware (ACLC) has drifted from it.
    func reassertLED() {
        if cfg.magsafe == 0 {
            if appliedLED > 0, helper_send("led 0") == 1 { appliedLED = 0 }  // handed back to macOS
            return
        }
        // ACLC is the SMC key behind the MagSafe light. Reading it needs no root; writing goes through the helper.
        var live: Int32 = -1
        let drifted = smc_u8("ACLC", &live) == 1 && Int(live) != cfg.magsafe
        if cfg.magsafe != appliedLED || drifted {
            if helper_send("led \(cfg.magsafe)") == 1 { appliedLED = cfg.magsafe }
        }
    }

    /// The policy, run on every battery event, setting change, wake, lease renewal and calibration hold end:
    /// 1. advance calibration, 2. set macOS's limit, 3. hold or release the charger, 4. sleep and MagSafe light.
    func update() {
        battery = Battery.read()
        let b = battery
        if !b.pluggedIn { topUp = false; sailingDown = false }
        if b.pluggedIn != wasPluggedIn { appliedLED = -1; wasPluggedIn = b.pluggedIn }  // macOS may reset the light on plug events
        var phase = Calibration(rawValue: cfg.calibration) ?? .off

        // Calibration: 100 % -> hold 1 h -> down to 15 % -> back to 100 % -> normal limit.
        // Phases advance on battery events; only the end of the 1-hour hold is timer driven (scheduleHoldEnd).
        switch phase {
        case .chargeFull where b.percent >= 100 && !b.charging:
            phase = .holdFull
            cfg.calibrationHoldUntil = Date().timeIntervalSince1970 + 3600
            scheduleHoldEnd()
        case .holdFull where Date().timeIntervalSince1970 >= cfg.calibrationHoldUntil:
            phase = .dischargeLow
        case .dischargeLow where b.percent <= 15:
            phase = .rechargeFull
        case .rechargeFull where b.percent >= 100 && !b.charging:
            phase = .off
        default: break
        }
        if phase.rawValue != cfg.calibration { cfg.calibration = phase.rawValue; cfg.save() }

        // 1. macOS's own limit: exact for 80-100 %, 80 % as the ceiling for lower limits.
        // Top-up and the charging phases of calibration lift macOS's limit to 100 %. Limits below 80 % use 80 %
        // here, and sailing (below) keeps the battery under the real limit. mcl_set runs only when the target changes.
        let full = topUp || phase == .chargeFull || phase == .holdFull || phase == .rechargeFull
        let target = full ? 100 : max(cfg.limit, 80)
        if target != appliedLimit {
            if mcl_set(Int32(target)) == 1 { appliedLimit = target } else { reason = "Couldn't set macOS charge limit" }
        }

        // 2. Should the charger be held off (battery powers the Mac)?
        let t = b.temperature
        if cfg.heatLimit > 0 && !t.isNaN {  // 2 °C hysteresis so it doesn't flap
            if t >= Double(cfg.heatLimit) { heatPaused = true } else if t <= Double(cfg.heatLimit) - 2 { heatPaused = false }
        } else { heatPaused = false }
        // The level the policy aims for: 100 while charging to full, otherwise the chosen limit.
        let effective = full ? 100 : cfg.limit
        // Sailing (limits below 80 %): from the limit the charger is cut until the battery drains to
        // limit - sailing, then it is released and macOS charges again (up to its 80 % ceiling).
        if cfg.limit < 80 && !full {  // sailing between limit - sailing and limit
            if b.percent >= cfg.limit { sailingDown = true } else if b.percent <= cfg.limit - cfg.sailing { sailingDown = false }
        } else { sailingDown = false }
        // Hold the charger off while calibration drains to 15 %, while sailing down, or while heat protection
        // has paused charging below the target. Unplugged, top-up and calibration charging never hold.
        let hold: Bool
        if !b.pluggedIn { hold = false }
        else if phase == .dischargeLow { hold = b.percent > 15 }
        else if full { hold = false }
        else if sailingDown { hold = true }
        else { hold = heatPaused && b.percent < effective }
        hold ? holdCharger() : releaseCharger()

        // 3. Keep the Mac awake while it has a job to finish.
        // Busy = a calibration is in progress; heat pauses and sailing don't need to keep the Mac awake.
        let busy = phase != .off || (hold && !heatPaused && !sailingDown && b.pluggedIn)
        setSleepPrevented(busy && cfg.preventSleep)

        // 4. MagSafe light. macOS resets this (ACLC) on wake/charger events, so re-assert the user's choice.
        reassertLED()
        if cfg.magsafe != 0 && ledTimer == nil {   // poll only while a non-automatic light is chosen
            ledTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in app.reassertLED() }
        } else if cfg.magsafe == 0 {
            ledTimer?.invalidate(); ledTimer = nil
        }

        reason = describe(phase: phase, hold: hold, effective: effective)
        render()
    }

    /// Builds the status line for the menu header, most specific situation first.
    func describe(phase: Calibration, hold: Bool, effective: Int) -> String {
        let b = battery
        switch phase {
        case .chargeFull: return "Calibrating: charging to 100%"
        case .holdFull: return "Calibrating: holding at 100% until \(timeString(cfg.calibrationHoldUntil))"
        case .dischargeLow: return "Calibrating: discharging to 15%"
        case .rechargeFull: return "Calibrating: recharging to 100%"
        case .off: break
        }
        if !b.pluggedIn { return b.minutesLeft > 0 ? "On battery · \(duration(b.minutesLeft)) left" : "On battery" }
        if hold && !adapterHeld { return "Needs the helper (sudo ./install-helper.sh)" }
        if heatPaused && hold { return String(format: "Paused: battery hot (%.0f °C)", b.temperature) }
        if hold { return "Discharging to \(sailingDown ? cfg.limit - cfg.sailing : effective)%" }
        if topUp { return b.charging ? "Topping up to 100%" : "Topped up" }
        if b.charging { return b.minutesLeft > 0 ? "Charging · \(duration(b.minutesLeft)) to full" : "Charging" }
        // macOS itself runs the Mac from the battery (charger idle) until it is back at the limit.
        if b.percent > effective + 1 { return b.batteryWatts < -0.5 ? "Using battery down to \(effective)% limit" : "Above \(effective)% limit" }
        if b.percent >= effective - 1 && effective < 100 { return "Holding at \(effective)% limit" }
        return b.percent >= 100 ? "Fully charged" : "Not charging"
    }

    // MARK: charger hold (root helper, leased)

    /// Asks the helper to cut the charger for a 300 s lease, renewed every 120 s through update().
    /// If the app stops renewing (crash, quit, hang), the helper turns the charger back on when the lease ends.
    func holdCharger() {
        guard helper_send("adapter off 300") == 1 else { adapterHeld = false; return }
        adapterHeld = true
        if leaseTimer == nil {  // renew well before the 300 s lease runs out
            leaseTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in app.update() }
        }
    }

    /// Stops renewing and turns the charger back on. Safe to call when nothing is held.
    func releaseCharger() {
        leaseTimer?.invalidate()
        leaseTimer = nil
        guard adapterHeld else { return }
        if helper_send("adapter on") == 1 { adapterHeld = false }
    }

    /// Holds a PreventUserIdleSystemSleep assertion while on; the display can still sleep.
    func setSleepPrevented(_ on: Bool) {
        if on && sleepAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Charge: finishing battery job" as CFString,
                                        &sleepAssertion)
        } else if !on && sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    /// Re-runs the policy when the calibration hold ends (at least 1 s from now if the deadline has passed).
    func scheduleHoldEnd() {
        holdTimer?.invalidate()
        let delay = max(1, cfg.calibrationHoldUntil - Date().timeIntervalSince1970)
        holdTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in app.update() }
    }

    // MARK: menu bar

    var customIcon: (path: String, image: NSImage)?  // loaded once per chosen file, not on every redraw

    /// Updates the menu bar item: custom picture or mascot, plus the optional percentage text.
    func render() {
        let b = battery
        let overLimit = !topUp && b.percent > cfg.limit + 1
        if !cfg.iconPath.isEmpty && customIcon?.path != cfg.iconPath {
            customIcon = NSImage(contentsOfFile: cfg.iconPath).map { image in
                let h = NSStatusBar.system.thickness - 2  // fill the menu bar, keeping the picture's proportions
                image.size = NSSize(width: (h * image.size.width / max(1, image.size.height)).rounded(), height: h)
                return (cfg.iconPath, image)
            }
        }
        if cfg.iconPath.isEmpty { customIcon = nil }
        statusItem.button?.image = customIcon?.image ?? buddyImage(percent: b.percent, charging: b.charging, overLimit: overLimit)
        statusItem.button?.setAccessibilityLabel("Battery \(b.percent)%")
        statusItem.button?.title = cfg.showPercent ? " \(b.percent)%" : ""
    }

    /// Built right before the menu is shown, never in the background.
    func menuNeedsUpdate(_ m: NSMenu) { buildMenu() }

    /// Re-reads the battery including watts; called when the menu is built and every 2 s while it is open.
    func refreshHeader() {
        battery = Battery.read(withPower: true)
        header.show(battery, limit: topUp ? 100 : cfg.limit, status: reason)
    }

    /// Rebuilds the whole menu. Options that need the root helper are greyed out until it is installed;
    /// Low Power Mode is enabled only when the installed helper matches the one bundled in this app.
    func buildMenu() {
        AppleHealth.refresh()  // no-op unless the cached value is a day old
        menu.removeAllItems()
        refreshHeader()
        let headerItem = NSMenuItem()
        headerItem.view = header
        menu.addItem(headerItem)
        menu.addItem(.separator())

        let helper = helperState
        let extras = helper != .missing  // features that need the root helper
        submenu("Charge limit", limitOptions.map { ($0 == 100 ? "100% (no limit)" : "\($0)%", $0) }, cfg.limit,
                enabled: { extras || $0 >= 80 }) { app.cfg.limit = $0 }
        if cfg.limit < 80 {
            submenu("Sailing range", [3, 5, 10].map { ("\($0)%", $0) }, cfg.sailing) { app.cfg.sailing = $0 }
        }
        toggle("Charge to Full Now (until unplugged)", topUp) { app.topUp.toggle() }
        submenu("Heat protection", [("Off", 0), ("Above 35 °C", 35), ("Above 40 °C", 40)], cfg.heatLimit,
                enabled: { extras || $0 == 0 }) { app.cfg.heatLimit = $0 }
        submenu("MagSafe light", [("Automatic", 0), ("Off", 1), ("Green", 3), ("Orange", 4)], cfg.magsafe,
                enabled: { extras || $0 == 0 }) { app.cfg.magsafe = $0 }
        let calibrating = cfg.calibration != Calibration.off.rawValue
        action(calibrating ? "Stop calibration" : "Calibrate battery (100 → 15 → 100%)", enabled: extras || calibrating) {
            app.cfg.calibration = calibrating ? Calibration.off.rawValue : Calibration.chargeFull.rawValue
            if calibrating { app.holdTimer?.invalidate() }
        }
        // Low Power Mode is set with pmset through the helper. Menu values: 0 off, 1 only on battery, 2 always.
        let (lpmAC, lpmBattery) = lowPowerModes()
        let lpm = lpmAC && lpmBattery ? 2 : lpmBattery ? 1 : 0
        submenu("Low Power Mode", [("Off", 0), ("Only on Battery", 1), ("Always", 2)], lpm,
                enabled: { _ in helper == .current }) { v in _ = helper_send("lowpower \(v == 2 ? 1 : 0) \(v >= 1 ? 1 : 0)") }
        if helper != .current {
            let note = NSMenuItem(title: "Greyed-out features need a one-time setup", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
            action(helper == .missing ? "Enable extra features… (admin password)" : "Update helper… (admin password)") {
                app.installHelper()
            }
        }
        action("Battery Settings…") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!)
        }
        menu.addItem(.separator())
        toggle("Keep awake while discharging/calibrating", cfg.preventSleep) { app.cfg.preventSleep.toggle() }
        toggle("Show percentage", cfg.showPercent) { app.cfg.showPercent.toggle() }
        let iconMenu = NSMenu()
        let mascot = item("Built-in mascot") { app.cfg.iconPath = "" }
        mascot.state = cfg.iconPath.isEmpty ? .on : .off
        iconMenu.addItem(mascot)
        let custom = item(cfg.iconPath.isEmpty ? "Choose image…" : "Image: \((cfg.iconPath as NSString).lastPathComponent) — change…") {
            app.chooseIcon()
        }
        custom.state = cfg.iconPath.isEmpty ? .off : .on
        iconMenu.addItem(custom)
        let iconParent = NSMenuItem(title: "Menu bar icon", action: nil, keyEquivalent: "")
        iconParent.submenu = iconMenu
        menu.addItem(iconParent)
        // Start at login registers this Charge.app bundle as a login item through SMAppService.
        let login = SMAppService.mainApp
        let loginItem = NSMenuItem(title: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = login.status == .enabled ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // MARK: menu helpers (closures stored on items, so no selector per option)

    /// Wraps a closure as an Objective-C target so a menu item can run Swift code.
    final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    /// Every menu choice runs its closure, then saves the settings and re-applies the policy.
    func item(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let a = Action { run(); app.cfg.save(); app.update() }
        let i = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: "")
        i.target = a
        i.representedObject = a  // keeps the action alive
        return i
    }

    func action(_ title: String, enabled: Bool = true, _ run: @escaping () -> Void) {
        let i = item(title, run)
        if !enabled { i.action = nil }  // greyed out
        menu.addItem(i)
    }
    func toggle(_ title: String, _ on: Bool, _ run: @escaping () -> Void) {
        let i = item(title, run)
        i.state = on ? .on : .off
        menu.addItem(i)
    }
    func submenu(_ title: String, _ options: [(String, Int)], _ current: Int, enabled: (Int) -> Bool = { _ in true },
                 _ set: @escaping (Int) -> Void) {
        let sub = NSMenu()
        for (name, value) in options {
            let i = item(name) { set(value) }
            i.state = value == current ? .on : .off
            if !enabled(value) { i.action = nil }  // greyed out
            sub.addItem(i)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = sub
        menu.addItem(parent)
    }

    /// Lets the user pick any picture (PNG with transparency looks best) as the menu-bar icon.
    func chooseIcon() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .gif]
        panel.message = "Choose a picture for the menu bar icon"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Keep a private copy, so moving or deleting the original doesn't break the icon.
        let copy = supportDir.appendingPathComponent("icon." + url.pathExtension)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: copy)
        guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return }
        cfg.iconPath = copy.path
        customIcon = nil
        cfg.save()
        render()
    }

    /// Installs the root helper through the standard macOS admin password dialog (no Terminal needed).
    func installHelper() {
        guard let script = Bundle.main.path(forResource: "install-helper", ofType: "sh") else { return }
        // Runs the bundled install-helper.sh as root, passing this user's uid so the helper obeys only them.
        let source = "do shell script quoted form of \"\(script)\" & \" \(getuid())\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error, (error["NSAppleScriptErrorNumber"] as? Int) != -128 {  // -128 = user cancelled
            let alert = NSAlert()
            alert.messageText = "Setup failed"
            alert.informativeText = error["NSAppleScriptErrorMessage"] as? String ?? "\(error)"
            alert.runModal()
        }
        appliedLED = -1
        update()
    }

    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        try? (s.status == .enabled ? s.unregister() : s.register())
    }

    /// `Charge limit 80`, `Charge topup`, `Charge calibrate`, ... (sent by the CLI / Shortcuts).
    func command(_ c: String) {
        let parts = c.split(separator: " ").map(String.init)
        switch parts.first {
        // Accepts 20-100 (the menu offers 50-100). Limits below 80 still need the helper to take effect.
        case "limit": if let v = Int(parts.last ?? ""), (20...100).contains(v) { cfg.limit = v }
        case "topup": topUp = true
        case "calibrate": cfg.calibration = Calibration.chargeFull.rawValue
        default: return
        }
        cfg.save()
        update()
    }
}

// Formatting helpers for the status line.
func duration(_ minutes: Int) -> String { minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m" }
func timeString(_ t: Double) -> String {
    let f = DateFormatter()
    f.timeStyle = .short
    return f.string(from: Date(timeIntervalSince1970: t))
}

// CLI mode: `status` and `login on|off` run here; anything else is forwarded to the running app.
let args = CommandLine.arguments.dropFirst()
if !args.isEmpty {
    if args.first == "login" {  // runs as the bundle's executable, so mainApp is Charge.app
        let s = SMAppService.mainApp
        try? (args.last == "off" ? s.unregister() : s.register())
        print("start at login:", s.status == .enabled)
    } else if args.first == "status" {
        AppleHealth.percent = AppleHealth.fetch()
        let b = Battery.read(withPower: true)
        print("charged=\(b.percent)% charging=\(b.charging) plugged=\(b.pluggedIn) limit=\(mcl_get())% health=\(b.health)% "
              + "cycles=\(b.cycles) temp=\(String(format: "%.1f", b.temperature))C helper=\(helper_send("ping") == 1)")
    } else {
        // Everything else (limit N, topup, calibrate) goes to the running app; it ignores unknown commands.
        DistributedNotificationCenter.default().postNotificationName(.init("local.charge.command"),
                                                                     object: args.joined(separator: " "), deliverImmediately: true)
    }
    exit(0)
}

// GUI mode. The accessory policy keeps Charge out of the Dock (Info.plist also sets LSUIElement).
let app = App()
NSApplication.shared.delegate = app
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.run()
