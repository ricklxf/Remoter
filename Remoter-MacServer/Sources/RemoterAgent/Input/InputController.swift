import Foundation
import CoreGraphics
import AppKit
import ApplicationServices
import IOKit
import IOKit.hidsystem
import Carbon.HIToolbox

final class InputController {
    var screenWidth: Int
    var screenHeight: Int
    // Global-coordinate origin of the captured display: client coordinates
    // are normalized [0,1] within *that display*, but CGEvent's
    // mouseCursorPosition is in the global desktop space where a secondary
    // display starts at its CGDisplayBounds origin, not (0,0).
    var originX: Double
    var originY: Double
    private var loggedAccessibility = false
    private var pressedKeys = Set<CGKeyCode>()

    // CGEvent.post() is a synchronous IPC call to WindowServer, made
    // directly on whatever thread handles the incoming WS message — if it's
    // ever slow, that thread (and thus reading the next message) is
    // blocked. Capture-side frame throughput has been repeatedly observed
    // to collapse the instant input starts, recovering ~60-90s after it
    // stops, independent of network/decode (confirmed via zero backpressure
    // drops and zero decode-overload signals in the same window) — this
    // measures the one remaining unverified link in that chain: whether the
    // post() call itself is what's slow.
    private var postCount = 0
    private var postSlowCount = 0     // > 2ms
    private var postMaxMs: Double = 0
    private var postStatTick = Date()

    // Continuous scroll lifecycle tracking (macOS trackpad simulation)
    private var isScrollingContinuous = false
    private var scrollEndWorkItem: DispatchWorkItem?
    private let scrollLock = NSLock()
    private var lastMousePoint: CGPoint = .zero
    // 连击计数由被控端按时间和位置自行推算（客户端只发普通的按下/抬起）。
    private var clickCount: Int64 = 1
    private var lastClickDown: (button: String, point: CGPoint, at: TimeInterval)?
    // 点击诊断：最近 2 秒的移动轨迹、本次按下时刻（移动与按键可能来自不同线程）。
    private let traceLock = NSLock()
    private var moveTrace: [(at: TimeInterval, point: CGPoint)] = []
    private var pressedAt: TimeInterval = 0
    private lazy var smoothScroller = SmoothScrollEngine(controller: self)

    init(screenWidth: Int, screenHeight: Int, originX: Double = 0, originY: Double = 0) {
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.originX = originX
        self.originY = originY
    }

    private func timedPost(_ e: CGEvent, tap: CGEventTapLocation) {
        // Tag every event we inject so InputLocker's tap can tell "Remoter
        // injected this" apart from "real hardware produced this" and let
        // ours through even while local physical input is locked out.
        e.setIntegerValueField(.eventSourceUserData, value: InputLocker.injectedTag)
        let t0 = CFAbsoluteTimeGetCurrent()
        e.post(tap: tap)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        postCount += 1
        if ms > 2 { postSlowCount += 1 }
        if ms > postMaxMs { postMaxMs = ms }
        let now = Date()
        if now.timeIntervalSince(postStatTick) >= 5 {
            ConnectionLogger.shared.logStep(sessionId: "input", step: "post_5s",
                detail: "count=\(postCount) slow=\(postSlowCount) maxMs=\(String(format: "%.1f", postMaxMs))")
            postCount = 0
            postSlowCount = 0
            postMaxMs = 0
            postStatTick = now
        }
    }

    // dragging: nil while no button is held (plain hover), or "left"/"right"/
    // "middle" while one is — macOS distinguishes .mouseMoved from
    // .leftMouseDragged etc. as separate event TYPES, not a move event plus
    // a button-state flag. Controls that select-by-drag (text fields, the
    // browser's address bar, sliders) specifically listen for the dragged
    // type, so without this they never see a drag — only disconnected
    // moves + a separate down/up, which looks like a click, not a drag.
    func mouseMove(x: Double, y: Double, dragging: String? = nil) {
        if !loggedAccessibility {
            loggedAccessibility = true
            NSLog("[Input] accessibility trusted=%d", AXIsProcessTrusted() ? 1 : 0)
        }
        let pt = cgPoint(x: x, y: y)
        scrollLock.lock()
        lastMousePoint = pt
        scrollLock.unlock()
        recordMove(pt)
        let src = CGEventSource(stateID: .hidSystemState)
        let (type, btn): (CGEventType, CGMouseButton) = switch dragging {
        case "right":  (.rightMouseDragged, .right)
        case "middle": (.otherMouseDragged, .center)
        case "left":   (.leftMouseDragged,  .left)
        default:       (.mouseMoved,        .left)
        }
        guard let e = CGEvent(mouseEventSource: src, mouseType: type,
                              mouseCursorPosition: pt, mouseButton: btn) else {
            print("[Input] mouseMove: CGEvent creation failed")
            return
        }
        timedPost(e, tap: .cgSessionEventTap)
    }

    func mouseButton(button: String, down: Bool, x: Double, y: Double) {
        let pt = cgPoint(x: x, y: y)
        scrollLock.lock()
        lastMousePoint = pt
        scrollLock.unlock()
        let (type, btn): (CGEventType, CGMouseButton) = switch (button, down) {
        case ("right", true):   (.rightMouseDown, .right)
        case ("right", false):  (.rightMouseUp,   .right)
        case ("middle", true):  (.otherMouseDown, .center)
        case ("middle", false): (.otherMouseUp,   .center)
        case (_, true):         (.leftMouseDown,  .left)
        default:                (.leftMouseUp,    .left)
        }
        let src = CGEventSource(stateID: .hidSystemState)
        guard let e = CGEvent(mouseEventSource: src, mouseType: type,
                              mouseCursorPosition: pt, mouseButton: btn) else { return }
        // Without an explicit click count, some apps' tracking areas/gesture
        // recognizers ignore the synthetic down/up as not a "real" click.
        if down { registerClickDown(button: button, point: pt) }
        e.setIntegerValueField(.mouseEventClickState, value: clickCount)
        if down { logClick(button: button, x: x, y: y, point: pt) } else { logRelease(button: button, point: pt) }
        // Left clicks go to .cghidEventTap so Keybot's Ctrl+click → Cmd+click
        // rule (at .cgSessionEventTap) sees remote clicks too.
        let tap: CGEventTapLocation = (type == .leftMouseDown || type == .leftMouseUp)
            ? .cghidEventTap
            : .cgSessionEventTap
        timedPost(e, tap: tap)
    }

    private func recordMove(_ point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        traceLock.lock()
        defer { traceLock.unlock() }
        moveTrace.append((now, point))
        if let first = moveTrace.firstIndex(where: { now - $0.at <= 2 }), first > 0 {
            moveTrace.removeFirst(first)
        }
    }

    /// 点击前 2 秒的移动轨迹（最多抽 12 个点），格式 `-毫秒:(x,y)`：
    /// 用来区分“光标确实移到了那里”和“凭空出现的一次点击”。
    private func traceSummary() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        traceLock.lock()
        let recent = moveTrace.filter { now - $0.at <= 2 }
        pressedAt = now
        traceLock.unlock()
        guard !recent.isEmpty else { return "moves=0" }
        let step = max(1, Int((Double(recent.count) / 11).rounded(.up)))
        var picked = stride(from: 0, to: recent.count, by: step).map { recent[$0] }
        if (recent.count - 1) % step != 0 { picked.append(recent[recent.count - 1]) }
        let path = picked
            .map { String(format: "-%.0f:(%.0f,%.0f)", (now - $0.at) * 1000, $0.point.x, $0.point.y) }
            .joined(separator: " ")
        return "moves=\(recent.count) trail=\(path)"
    }

    private func logRelease(button: String, point: CGPoint) {
        traceLock.lock()
        let held = ProcessInfo.processInfo.systemUptime - pressedAt
        traceLock.unlock()
        ConnectionLogger.shared.logStep(sessionId: "input", step: "click_up",
            detail: String(format: "%@ pt=(%.0f,%.0f) held_ms=%.0f", button, point.x, point.y, held * 1000))
    }

    private func registerClickDown(button: String, point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastClickDown, last.button == button,
           now - last.at <= NSEvent.doubleClickInterval,
           abs(point.x - last.point.x) <= 5, abs(point.y - last.point.y) <= 5 {
            clickCount += 1
        } else {
            clickCount = 1
        }
        lastClickDown = (button, point, now)
    }

    /// 排查“点一下窗口就被别的窗口盖住”：记录注入前光标下最上层的几个窗口、
    /// 当时按住的修饰键，以及 0.5 秒后的前台应用。只记应用名和窗口尺寸，不记标题。
    private func logClick(button: String, x: Double, y: Double, point: CGPoint) {
        let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var under: [String] = []
        for info in windows {
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict), rect.contains(point),
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            under.append("\(owner)[L\(layer) \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))]")
            // layer 0 是普通应用窗口：记到它为止
            if layer <= 0 || under.count >= 4 { break }
        }
        let flags = CGEventSource.flagsState(.hidSystemState)
        let mods = [(CGEventFlags.maskCommand, "cmd"), (.maskControl, "ctrl"),
                    (.maskAlternate, "opt"), (.maskShift, "shift")]
            .filter { flags.contains($0.0) }.map { $0.1 }.joined(separator: "+")
        let detail = String(format: "%@ n=(%.4f,%.4f) pt=(%.0f,%.0f) count=%lld mods=%@ under=%@",
                            button, x, y, point.x, point.y, clickCount,
                            mods.isEmpty ? "-" : mods, under.joined(separator: " > "))
        ConnectionLogger.shared.logStep(sessionId: "input", step: "click", detail: detail)
        ConnectionLogger.shared.logStep(sessionId: "input", step: "click_trail", detail: traceSummary())
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            ConnectionLogger.shared.logStep(sessionId: "input", step: "click_front",
                detail: NSWorkspace.shared.frontmostApplication?.localizedName ?? "?")
        }
    }

    func injectScrollStep(stepX: Int32, stepY: Int32) {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel,
                              wheelCount: 2, wheel1: stepY, wheel2: stepX, wheel3: 0) else { return }
        scrollLock.lock()
        let loc = lastMousePoint
        scrollLock.unlock()
        if loc != .zero {
            e.location = loc
        }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // Explicitly 0 (non-touchpad mouse wheel): non-zero scrollPhase tells
        // macOS/Chrome this is a trackpad two-finger gesture and triggers
        // elastic rubber-banding even on non-scrollable pages like google.com.
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(stepY))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(stepX))
        timedPost(e, tap: .cgSessionEventTap)
    }

    /// px/py (pixels) when the client sends them, else dx/dy (wheel notches,
    /// older clients).
    /// isPrecise indicates continuous high-frequency touchpad input vs mechanical wheel.
    func mouseScroll(dx: Int, dy: Int, px: Int? = nil, py: Int? = nil, isPrecise: Bool? = nil) {
        let rawPx = px ?? (dx * 100)
        let rawPy = py ?? (dy * 100)
        guard rawPx != 0 || rawPy != 0 else { return }

        // Determine whether this is a continuous touchpad gesture or discrete mechanical notch
        let continuous = isPrecise ?? (abs(rawPy) < 40 && rawPy != 0 && rawPy % 100 != 0 && rawPy % 120 != 0)

        if continuous {
            // High-frequency continuous touchpad gesture: 1:1 direct injection
            smoothScroller.stop()
            let src = CGEventSource(stateID: .hidSystemState)
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel,
                                  wheelCount: 2, wheel1: Int32(-rawPy), wheel2: Int32(-rawPx), wheel3: 0) else { return }
            scrollLock.lock()
            let loc = lastMousePoint
            scrollLock.unlock()
            if loc != .zero {
                e.location = loc
            }

            scrollLock.lock()
            scrollEndWorkItem?.cancel()
            let phase: CGScrollPhase = isScrollingContinuous ? .changed : .began
            isScrollingContinuous = true
            scrollLock.unlock()

            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(-rawPy))
            e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(-rawPx))
            timedPost(e, tap: .cgSessionEventTap)

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.scrollLock.lock()
                guard self.isScrollingContinuous else { self.scrollLock.unlock(); return }
                self.isScrollingContinuous = false
                let endLoc = self.lastMousePoint
                self.scrollLock.unlock()

                if let endEvent = CGEvent(scrollWheelEvent2Source: src, units: .pixel,
                                          wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0) {
                    if endLoc != .zero {
                        endEvent.location = endLoc
                    }
                    endEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    endEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.ended.rawValue))
                    self.timedPost(endEvent, tap: .cgSessionEventTap)
                }
            }
            scrollLock.lock()
            scrollEndWorkItem = work
            scrollLock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        } else {
            // Mechanical mouse wheel notch (Windows / USB mouse):
            // Smooth 120Hz physics interpolation gives butter-smooth ProMotion feel
            smoothScroller.addDelta(px: Double(-rawPx), py: Double(-rawPy))
        }
    }

    // UU-style CapsLock tracking: syncs with IOHIDSystem (IOHIDGetModifierLockState /
    // IOHIDSetModifierLockState / IOHIDPostEvent) + CGEvent(.flagsChanged, .maskAlphaShift),
    // and carries .maskAlphaShift on subsequent key events so macOS & CJK IMEs (WeType,
    // Sogou, Apple Pinyin) natively output uppercase ASCII letters while CapsLock is ON.
    private var virtualCapsLockOn = false
    private var lastNonAsciiSourceID: String?

    private static let modifierKeyFlags: [CGKeyCode: CGEventFlags] = [
        54: .maskCommand,   // MetaRight
        55: .maskCommand,   // MetaLeft
        56: .maskShift,     // ShiftLeft
        58: .maskAlternate, // AltLeft
        59: .maskControl,   // ControlLeft
        60: .maskShift,     // ShiftRight
        61: .maskAlternate, // AltRight
        62: .maskControl,   // ControlRight
    ]

    static func mapWebKeyCode(_ code: String) -> CGKeyCode? {
        keyCodeMap[code]
    }

    static func computeKeyFlags(
        code: String,
        modifiers: [String],
        virtualCapsLockOn: Bool,
        down: Bool
    ) -> (flags: CGEventFlags, isModifierKey: Bool) {
        var flags = CGEventFlags()
        for mod in modifiers {
            switch mod {
            case "meta", "cmd": flags.insert(.maskCommand)
            case "shift":       flags.insert(.maskShift)
            case "alt":         flags.insert(.maskAlternate)
            case "ctrl":        flags.insert(.maskControl)
            default: break
            }
        }
        if virtualCapsLockOn {
            flags.insert(.maskAlphaShift)
        }
        if let keyCode = keyCodeMap[code], let modFlag = Self.modifierKeyFlags[keyCode] {
            if down {
                flags.insert(modFlag)
            } else {
                flags.remove(modFlag)
            }
            return (flags, true)
        }
        return (flags, false)
    }

    /// UU-style CapsLock toggle: updates IOHIDSystem modifier lock state, posts a real
    /// NX_FLAGSCHANGED HID event + CGEvent(.flagsChanged, virtualKey: 57), and honors
    /// macOS's "Use Caps Lock key to switch to and from ABC" (TISRomanSwitchState) when enabled.
    private func handleCapsLockToggle() {
        // Check macOS "Use Caps Lock to switch ABC" preference first
        let romanSwitch = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["TISRomanSwitchState"] as? Int == 1
        if romanSwitch {
            toggleInputSourceRomanSwitch()
            return
        }

        // Sync with real OS CapsLock state if readable, then flip
        var currentOSState: Bool = virtualCapsLockOn
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        var connect: io_connect_t = 0
        var hidOpened = false
        if service != 0 {
            if IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS {
                hidOpened = true
                var osState = false
                if IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &osState) == KERN_SUCCESS {
                    currentOSState = osState
                }
            }
        }
        defer {
            if hidOpened { IOServiceClose(connect) }
            if service != 0 { IOObjectRelease(service) }
        }

        let nextState = !currentOSState
        virtualCapsLockOn = nextState

        if hidOpened {
            let setKr = IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), nextState)
            var ev = NXEventData()
            ev.key.keyCode = 57 // kVK_CapsLock
            let hidFlags: UInt32 = nextState ? UInt32(NX_ALPHASHIFTMASK) : 0
            let postKr = IOHIDPostEvent(
                connect,
                UInt32(NX_FLAGSCHANGED),
                IOGPoint(x: 0, y: 0),
                &ev,
                UInt32(kNXEventDataVersion),
                hidFlags,
                IOOptionBits(kIOHIDSetGlobalEventFlags)
            )
            ConnectionLogger.shared.logStep(
                sessionId: "input",
                step: "capslock_toggle",
                detail: "on=\(nextState) setKr=\(setKr) postKr=\(postKr)"
            )
        }

        // Also post CGEvent(.flagsChanged) for virtualKey 57 at .cghidEventTap so
        // third-party IMEs (e.g. WeType / Sogou) and event taps immediately observe CapsLock.
        let src = CGEventSource(stateID: .hidSystemState)
        if let e = CGEvent(keyboardEventSource: src, virtualKey: 57, keyDown: true) {
            e.type = .flagsChanged
            e.flags = nextState ? [.maskAlphaShift] : []
            timedPost(e, tap: .cghidEventTap)
        }
    }

    /// Toggles between the current non-ASCII IME (e.g. WeType/Pinyin) and ABC English
    /// on the main thread when macOS TISRomanSwitchState is enabled.
    private func toggleInputSourceRomanSwitch() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let cur = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
                  let rawID = TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) else { return }
            let curID = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
            let isAscii: Bool = {
                guard let raw = TISGetInputSourceProperty(cur, kTISPropertyInputSourceIsASCIICapable) else { return false }
                return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue())
            }()

            if !isAscii {
                self.lastNonAsciiSourceID = curID
                if let ascii = TISCopyCurrentASCIICapableKeyboardInputSource()?.takeRetainedValue() {
                    TISSelectInputSource(ascii)
                }
            } else if let prevID = self.lastNonAsciiSourceID,
                      let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource],
                      let prev = list.first(where: { src in
                          guard let r = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return false }
                          return (Unmanaged<CFString>.fromOpaque(r).takeUnretainedValue() as String) == prevID
                      }) {
                TISSelectInputSource(prev)
            }
        }
    }

    func keyEvent(code: String, down: Bool, modifiers: [String]) {
        if code == "CapsLock" {
            if down { handleCapsLockToggle() }
            return
        }

        let src = CGEventSource(stateID: .hidSystemState)
        guard let keyCode = Self.mapWebKeyCode(code) else {
            NSLog("[Input] keyEvent: unknown code=%@", code)
            return
        }
        guard let e = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: down) else {
            NSLog("[Input] keyEvent: CGEvent creation failed code=%@", code)
            return
        }

        let (flags, isModifierKey) = Self.computeKeyFlags(
            code: code,
            modifiers: modifiers,
            virtualCapsLockOn: virtualCapsLockOn,
            down: down
        )
        // Modifier keys must be posted as .flagsChanged with consistent flag
        // state so KeybotEventTap.handleFlags tracks press/release cleanly.
        if isModifierKey {
            e.type = .flagsChanged
        }
        e.flags = flags
        // Post at .cghidEventTap so remote keys flow through .cgSessionEventTap
        // (InputLocker passes via injectedTag, then KeybotEventTap remaps rules).
        timedPost(e, tap: .cghidEventTap)

        if down { pressedKeys.insert(keyCode) } else { pressedKeys.remove(keyCode) }
    }

    /// Injects a unicode string directly (IME-composed text from the client
    /// — Chinese/Japanese/Korean etc). Raw key forwarding can't express
    /// composed text at all: the composition happened on the *client's* IME,
    /// so what arrives here is final text with no key sequence behind it.
    /// CGEvent carries the string via keyboardSetUnicodeString; chunked at
    /// 20 UTF-16 units per event, the documented safe payload limit.
    func typeText(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        let utf16 = Array(text.utf16)
        var i = 0
        while i < utf16.count {
            let chunk = Array(utf16[i..<min(i + 20, utf16.count)])
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up   = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return }
            // Clear inherited modifier flags (e.g. Shift/CapsLock from HID state) so
            // Unicode text injection is never altered by local modifier state or host IME.
            down.flags = []
            up.flags = []
            chunk.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
            }
            timedPost(down, tap: .cgAnnotatedSessionEventTap)
            timedPost(up,   tap: .cgAnnotatedSessionEventTap)
            i += 20
        }
    }

    func releaseAllKeys() {
        guard !pressedKeys.isEmpty else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        for keyCode in pressedKeys {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { continue }
            if Self.modifierKeyFlags[keyCode] != nil {
                e.type = .flagsChanged
            }
            e.flags = []
            timedPost(e, tap: .cghidEventTap)
        }
        pressedKeys.removeAll()
    }

    // MARK: - Private

    private func cgPoint(x: Double, y: Double) -> CGPoint {
        CGPoint(x: originX + x * Double(screenWidth), y: originY + y * Double(screenHeight))
    }
}

// Web KeyboardEvent.code → macOS virtual key code
private let keyCodeMap: [String: CGKeyCode] = [
    "KeyA": 0,   "KeyS": 1,   "KeyD": 2,   "KeyF": 3,   "KeyH": 4,   "KeyG": 5,
    "KeyZ": 6,   "KeyX": 7,   "KeyC": 8,   "KeyV": 9,   "KeyB": 11,  "KeyQ": 12,
    "KeyW": 13,  "KeyE": 14,  "KeyR": 15,  "KeyY": 16,  "KeyT": 17,
    "Digit1": 18, "Digit2": 19, "Digit3": 20, "Digit4": 21, "Digit6": 22,
    "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27,
    "Digit8": 28, "Digit0": 29, "BracketRight": 30,
    "KeyO": 31,  "KeyU": 32,  "BracketLeft": 33, "KeyI": 34, "KeyP": 35,
    "Enter": 36, "KeyL": 37,  "KeyJ": 38,  "Quote": 39, "KeyK": 40,
    "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44,
    "KeyN": 45,  "KeyM": 46,  "Period": 47, "Tab": 48,  "Space": 49,
    "Backquote": 50, "Backspace": 51, "Escape": 53,
    "MetaLeft": 55,  "MetaRight": 54, "ShiftLeft": 56,  "CapsLock": 57,
    "AltLeft": 58,   "ControlLeft": 59, "ShiftRight": 60, "AltRight": 61,
    "ControlRight": 62,
    "F1": 122, "F2": 120, "F3": 99,  "F4": 118, "F5": 96,  "F6": 97,
    "F7": 98,  "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111,
    "F13": 105, "F14": 107, "F15": 113, "F16": 106, "F17": 64, "F18": 72,
    "F19": 73,  "F20": 90,
    "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
    "Home": 115, "End": 119, "PageUp": 116, "PageDown": 121,
    "Delete": 117, "Insert": 114, "NumLock": 71,
    "Numpad0": 82, "Numpad1": 83, "Numpad2": 84, "Numpad3": 85, "Numpad4": 86,
    "Numpad5": 87, "Numpad6": 88, "Numpad7": 89, "Numpad8": 91, "Numpad9": 92,
    "NumpadDecimal": 65, "NumpadMultiply": 67, "NumpadAdd": 69,
    "NumpadSubtract": 78, "NumpadDivide": 75, "NumpadEnter": 76, "NumpadEqual": 81,
]

// MARK: - SmoothScrollEngine (借鉴 Mos & UU 远程 120Hz 丝滑阻尼物理引擎)

final class SmoothScrollEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var targetY: Double = 0
    private var targetX: Double = 0
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.remoter.smoothscroll", qos: .userInteractive)
    private var isAnimating = false
    private weak var controller: InputController?

    init(controller: InputController) {
        self.controller = controller
    }

    func addDelta(px: Double, py: Double) {
        lock.lock()
        // Direction reversal: drop what's still queued the other way instead
        // of netting against it — otherwise a fast spin leaves hundreds of
        // pixels "owed" and the page keeps travelling the old way for a
        // while after the wheel was turned back.
        if px * targetX < 0 { targetX = 0 }
        if py * targetY < 0 { targetY = 0 }
        targetX += px
        targetY += py
        let needStart = !isAnimating
        isAnimating = true
        lock.unlock()

        if needStart {
            startTimer()
        }
    }

    private func startTimer() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            // 120Hz 刷新率: 每 8.3ms 一帧
            t.schedule(deadline: .now(), repeating: .milliseconds(8))

            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                // stop() ran between this timer being queued and firing.
                guard self.isAnimating else {
                    self.timer?.cancel(); self.timer = nil
                    self.lock.unlock()
                    return
                }

                // 指数衰减系数 0.22：兼顾疾速跟手与丝滑渐停
                let friction = 0.22
                var stepY = self.targetY * friction
                var stepX = self.targetX * friction

                // 小余量快速收敛，避免无限微步拖尾
                if abs(stepY) < 1.0 || abs(self.targetY) < 1.0 {
                    stepY = self.targetY
                }
                if abs(stepX) < 1.0 || abs(self.targetX) < 1.0 {
                    stepX = self.targetX
                }

                self.targetY -= stepY
                self.targetX -= stepX

                let remainingY = self.targetY
                let remainingX = self.targetX
                let isEnding = abs(remainingY) < 0.2 && abs(remainingX) < 0.2
                if isEnding {
                    self.targetY = 0
                    self.targetX = 0
                    self.isAnimating = false
                    self.timer?.cancel()
                    self.timer = nil
                }
                self.lock.unlock()

                let intStepY = Int32(round(stepY))
                let intStepX = Int32(round(stepX))

                if intStepY != 0 || intStepX != 0 {
                    self.controller?.injectScrollStep(stepX: intStepX, stepY: intStepY)
                }
            }

            self.timer = t
            self.lock.unlock()
            t.resume()
        }
    }

    func stop() {
        lock.lock()
        timer?.cancel()
        timer = nil
        targetX = 0
        targetY = 0
        isAnimating = false
        lock.unlock()
    }
}
