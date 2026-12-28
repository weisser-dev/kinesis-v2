import AppKit
import IOKit.hidsystem
import KinesisCore

@MainActor
protocol MacControls {
    var trusted: Bool { get }
    func requestAccess()
    func post(_ action: MacAction) throws
    /// Presses or lets go of a recorded shortcut. A tap is a press and then a release;
    /// a hold presses at its start and lets go at its end.
    func press(_ shortcut: KeyShortcut, down: Bool) throws
    /// Where the pointer is now, in global display points with y growing downward.
    var cursorLocation: CGPoint? { get }
    /// The size of the main display in points.
    var displaySize: CGSize { get }
    /// Moves the pointer as close to this point as a real display allows, and returns where it went.
    /// While a button is held down the move is a drag with that button.
    func moveCursor(to point: CGPoint, dragging button: CGMouseButton?) throws -> CGPoint
    /// Presses or releases a mouse button at a point, or where the pointer is when the point is nil.
    /// `clicks` is 1 for a click and 2 for the second press of a double-click.
    func mouseButton(_ button: CGMouseButton, down: Bool, clicks: Int, at point: CGPoint?) throws
}

@MainActor
struct MacShortcuts: MacControls {
    nonisolated static let shortcutEventTag: Int64 = 0x4B494E45534953
    var trusted: Bool { CGPreflightPostEventAccess() }

    func requestAccess() {
        _ = CGRequestPostEventAccess()
    }

    var cursorLocation: CGPoint? { CGEvent(source: nil)?.location }

    var displaySize: CGSize { NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900) }

    func moveCursor(to point: CGPoint, dragging button: CGMouseButton?) throws -> CGPoint {
        guard trusted else { throw KinesisError(message: "Allow Kinesis in Accessibility to move the cursor.") }
        guard point.x.isFinite, point.y.isFinite else { return cursorLocation ?? point }
        let displays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(id.uint32Value)
        }
        let target = Self.cursorPosition(from: point, delta: .zero, displays: displays)
        let type: CGEventType = switch button {
        case .left?: .leftMouseDragged
        case .right?: .rightMouseDragged
        default: .mouseMoved
        }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: target, mouseButton: button ?? .left) else {
            throw KinesisError(message: "macOS couldn't create the cursor movement")
        }
        event.post(tap: .cghidEventTap)
        return target
    }

    static func cursorPosition(from origin: CGPoint, delta: SIMD2<Double>, displays: [CGRect]) -> CGPoint {
        let proposed = CGPoint(x: origin.x + delta.x, y: origin.y + delta.y)
        // Clamp to a real display, including monitors above or left of the primary.
        // Clamping only to the union would leave the cursor in gaps between screens.
        let candidates = displays.filter { $0.width >= 1 && $0.height >= 1 }.map {
            CGPoint(x: min(max(proposed.x, $0.minX), $0.maxX - 1),
                    y: min(max(proposed.y, $0.minY), $0.maxY - 1))
        }
        return candidates.min {
            hypot($0.x - proposed.x, $0.y - proposed.y) < hypot($1.x - proposed.x, $1.y - proposed.y)
        } ?? origin
    }

    func mouseButton(_ button: CGMouseButton, down: Bool, clicks: Int, at point: CGPoint?) throws {
        guard trusted else { throw KinesisError(message: "Allow Kinesis in Accessibility to click.") }
        guard let location = point ?? CGEvent(source: nil)?.location else { return }
        try Self.buttonEvent(button, down: down, clicks: clicks, at: location).post(tap: .cghidEventTap)
    }

    static func buttonEvent(_ button: CGMouseButton, down: Bool, clicks: Int, at location: CGPoint) throws -> CGEvent {
        let type: CGEventType = button == .right ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .leftMouseDown : .leftMouseUp)
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: button) else {
            throw KinesisError(message: "macOS couldn't create the mouse click")
        }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, min(clicks, 3))))
        return event
    }



    static func openAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Apps that take back and forward from mouse buttons 4 and 5. Everything else gets ⌘[ and ⌘],
    /// which VS Code would read as outdent and indent.
    static let navigationButtonApps: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "org.chromium.Chromium",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
    ]

    func post(_ action: MacAction) throws {
        guard action != .none else { return }
        guard trusted else { throw KinesisError(message: "Allow Kinesis in Accessibility to use Mac controls.") }
        if let direction = action.scrollDirection {
            try Self.scroll(direction: direction)
            return
        }
        if action == .back || action == .forward,
           let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.navigationButtonApps.contains(app) {
            try Self.navigationButton(back: action == .back)
            return
        }
        let (down, up) = try Self.events(for: action)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// When each shortcut went down, so a quick tap is still held for as long as a real one.
    private static var pressedAt: [KeyShortcut: Double] = [:]
    /// A real keypress lasts tens of milliseconds, and its keys go down a moment apart. Apps
    /// that check whether ⌥ is still held when Space arrives, as dictation apps do, miss a
    /// shortcut whose keys all go down and up in the same instant.
    static let keyGap: useconds_t = 12_000
    static let shortestPress = 0.08

    func press(_ shortcut: KeyShortcut, down: Bool) throws {
        guard trusted else { throw KinesisError(message: "Allow Kinesis in Accessibility to use Mac controls.") }
        let now = ProcessInfo.processInfo.systemUptime
        if !down, let pressed = Self.pressedAt.removeValue(forKey: shortcut) {
            let wait = Self.shortestPress - (now - pressed)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        }
        for (index, event) in try Self.events(for: shortcut, down: down).enumerated() {
            if index > 0 { usleep(Self.keyGap) }
            event.post(tap: .cghidEventTap)
        }
        if down { Self.pressedAt[shortcut] = ProcessInfo.processInfo.systemUptime }
    }

    static func flags(_ modifiers: KeyShortcut.Modifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    /// The bits a real keyboard adds to say which physical modifier key is down, left or
    /// right. Some shortcut handlers check them, so posted keys carry them too.
    static func deviceFlags(_ keyCode: UInt16) -> UInt64 {
        switch keyCode {
        case 59: 0x1 // left control
        case 56: 0x2 // left shift
        case 60: 0x4 // right shift
        case 55: 0x8 // left command
        case 54: 0x10 // right command
        case 58: 0x20 // left option
        case 61: 0x40 // right option
        case 62: 0x2000 // right control
        default: 0
        }
    }

    /// The events for pressing a recorded shortcut, or for letting it go. Like fingers on a
    /// keyboard: modifiers go down one at a time before the key and come up after it, so an
    /// app that watches modifiers, as a push-to-talk app does, sees them held.
    static func events(for shortcut: KeyShortcut, down: Bool) throws -> [CGEvent] {
        // The system's own keyboard state, as a real keyboard updates it. A private source
        // would keep the modifiers to itself, and global shortcuts such as ⌥Space, which
        // check what the keyboard is holding, would never see them.
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw KinesisError(message: "macOS couldn't create the keyboard shortcut")
        }
        /// The modifier keys down while an event is posted, as key codes.
        func flags(_ keys: [UInt16]) -> CGEventFlags {
            var mask = Self.flags(KeyShortcut.Modifiers(keys.compactMap { KeyShortcut.modifierKeys[$0] }))
            // Marks the event as typed, not coalesced, as a real keyboard's are.
            mask.insert(CGEventFlags(rawValue: 0x100))
            for key in keys { mask.insert(CGEventFlags(rawValue: deviceFlags(key))) }
            return mask
        }
        func key(_ code: UInt16, down: Bool, holding keys: [UInt16], modifierKey: Bool) throws -> CGEvent {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                throw KinesisError(message: "macOS couldn't create the keyboard shortcut")
            }
            if modifierKey { event.type = .flagsChanged }
            event.flags = flags(keys)
            event.setIntegerValueField(.eventSourceUserData, value: shortcutEventTag)
            return event
        }
        let modifierCodes = KeyShortcut.Modifiers.ordered.filter { shortcut.heldModifiers.contains($0.modifier) }.map(\.keyCode)
        var events: [CGEvent] = []
        var keys: [UInt16] = []
        if down {
            for code in modifierCodes {
                keys.append(code)
                try events.append(key(code, down: true, holding: keys, modifierKey: true))
            }
            if shortcut.isModifierOnly { keys.append(shortcut.keyCode) }
            try events.append(key(shortcut.keyCode, down: true, holding: keys, modifierKey: shortcut.isModifierOnly))
        } else {
            keys = modifierCodes
            try events.append(key(shortcut.keyCode, down: false, holding: keys, modifierKey: shortcut.isModifierOnly))
            for code in modifierCodes.reversed() {
                keys.removeAll { $0 == code }
                try events.append(key(code, down: false, holding: keys, modifierKey: true))
            }
        }
        return events
    }

    /// A quadratic ease-out distributes the same pixel distance over a decelerating burst.
    /// Round cumulative distance rather than individual deltas so no pixels are lost.
    static func scrollDeltas(direction: Int, pixels: Int32 = 120, steps: Int = 14) -> [Int32] {
        guard pixels > 0, steps > 0, direction == 1 || direction == -1 else { return [] }
        var previous: Int32 = 0
        return (1...steps).map { index in
            let t = Double(index) / Double(steps)
            let position = Int32((Double(pixels) * t * (2 - t)).rounded())
            defer { previous = position }
            return Int32(direction) * (position - previous)
        }
    }

    /// Consecutive gestures act like a trackpad flick: rapid repeats travel farther,
    /// while a pause or direction reversal restores fine-grained scrolling.
    struct ScrollAcceleration {
        private var lastDirection: Int?
        private var lastTime: Double?
        private var level = 1

        mutating func multiplier(direction: Int, at time: Double) -> Int {
            if lastDirection == direction, let lastTime, time >= lastTime, time - lastTime <= 0.8 {
                level = min(level + 1, 5)
            } else {
                level = 1
            }
            lastDirection = direction
            lastTime = time
            return level
        }
    }

    private static var scrollAcceleration = ScrollAcceleration()
    private static var scrollDirection: Int?
    private static var scrollGeneration: UInt64 = 0

    /// A decelerating burst of pixel scrolls goes to the window under the pointer.
    /// Positive is up. Reversing direction cancels outstanding events from the old direction.
    static func scroll(direction: Int, pixels: Int32 = 120, steps: Int = 14) throws {
        guard direction == 1 || direction == -1, pixels > 0, steps > 0 else { return }
        let multiplier = scrollAcceleration.multiplier(direction: direction, at: ProcessInfo.processInfo.systemUptime)
        // Lengthen fast bursts slightly to distribute the additional pixels smoothly.
        let distance = Int32(clamping: Int64(pixels) * Int64(multiplier))
        let deltas = scrollDeltas(direction: direction, pixels: distance, steps: steps + 3 * (multiplier - 1))
        if scrollDirection != direction {
            scrollDirection = direction
            scrollGeneration &+= 1
        }
        let generation = scrollGeneration
        for (index, step) in deltas.enumerated() where step != 0 {
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: step, wheel2: 0, wheel3: 0) else {
                throw KinesisError(message: "macOS couldn't create the scroll")
            }
            event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: shortcutEventTag)
            if index == 0 {
                event.post(tap: .cghidEventTap)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(12 * index)) {
                    guard generation == Self.scrollGeneration else { return }
                    event.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// Mouse button 4 (back) or 5 (forward) at the pointer.
    static func navigationButton(back: Bool) throws {
        guard let location = CGEvent(source: nil)?.location else { return }
        let button = CGMouseButton(rawValue: back ? 3 : 4)!
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: button) else {
                throw KinesisError(message: "macOS couldn't create the navigation button")
            }
            event.setIntegerValueField(.eventSourceUserData, value: shortcutEventTag)
            event.post(tap: .cghidEventTap)
        }
    }

    static func events(for action: MacAction) throws -> (CGEvent, CGEvent) {
        let mediaKey: Int?
        switch action {
        case .volumeUp: mediaKey = Int(NX_KEYTYPE_SOUND_UP)
        case .volumeDown: mediaKey = Int(NX_KEYTYPE_SOUND_DOWN)
        case .brightnessUp: mediaKey = Int(NX_KEYTYPE_BRIGHTNESS_UP)
        case .brightnessDown: mediaKey = Int(NX_KEYTYPE_BRIGHTNESS_DOWN)
        case .mute: mediaKey = Int(NX_KEYTYPE_MUTE)
        case .playPause: mediaKey = Int(NX_KEYTYPE_PLAY)
        default: mediaKey = nil
        }
        if let mediaKey {
            func event(down: Bool) throws -> CGEvent {
                // NX_SUBTYPE_AUX_CONTROL_BUTTONS encodes the media key and its up/down state.
                guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                    data1: (mediaKey << 16) | ((down ? 0xA : 0xB) << 8), data2: -1)?.cgEvent else {
                    throw KinesisError(message: "macOS couldn't create the media control")
                }
                return event
            }
            return try (event(down: true), event(down: false))
        }
        guard let key = action.keyCode,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw KinesisError(message: "macOS couldn't create the keyboard shortcut")
        }
        var flags: CGEventFlags = []
        if action.usesCommand { flags.insert(.maskCommand) }
        if action.usesControl { flags.insert(.maskControl) }
        if action.usesShift { flags.insert(.maskShift) }
        // Arrow events carry function/numeric-pad flags that macOS needs for its system shortcuts.
        down.flags.formUnion(flags)
        up.flags.formUnion(flags)
        down.setIntegerValueField(.eventSourceUserData, value: shortcutEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: shortcutEventTag)
        return (down, up)
    }
}
