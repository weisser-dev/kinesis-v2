import AppKit
import Testing
import KinesisCore
@testable import Kinesis

@Test @MainActor func systemShortcutsRetainArrowKeyIdentity() throws {
    for action in [MacAction.previousDesktop, .nextDesktop, .missionControl] {
        let (down, up) = try MacShortcuts.events(for: action)
        for event in [down, up] {
            let key = try #require(NSEvent(cgEvent: event))
            #expect(key.modifierFlags.contains([.control, .function, .numericPad]))
            #expect(!key.modifierFlags.contains(.command))
        }
        #expect(down.type == .keyDown)
        #expect(up.type == .keyUp)
    }
}

@Test @MainActor func dismissSendsUnmodifiedEscape() throws {
    let (down, up) = try MacShortcuts.events(for: .dismiss)
    for event in [down, up] {
        let key = try #require(NSEvent(cgEvent: event))
        #expect(key.keyCode == 53)
        #expect(event.getIntegerValueField(.eventSourceUserData) == MacShortcuts.shortcutEventTag)
        #expect(key.modifierFlags.intersection([.control, .command, .shift, .option, .function]).isEmpty)
    }
}

@Test @MainActor func mediaControlsEncodeBothPressAndRelease() throws {
    for (action, keyCode) in [(MacAction.playPause, 16), (.mute, 7), (.volumeUp, 0), (.volumeDown, 1), (.brightnessUp, 2), (.brightnessDown, 3)] {
        let (down, up) = try MacShortcuts.events(for: action)
        let press = try #require(NSEvent(cgEvent: down))
        let release = try #require(NSEvent(cgEvent: up))
        #expect(press.type == .systemDefined)
        #expect(press.subtype.rawValue == 8)
        #expect(press.data1 == (keyCode << 16) | 0xA00)
        #expect(release.data1 == (keyCode << 16) | 0xB00)
    }
}

@Test @MainActor func slideActionsSendUnmodifiedKeys() throws {
    for (action, keyCode) in [(MacAction.previousSlide, 123), (.nextSlide, 124), (.blackScreen, 11), (.fullScreen, 3)] {
        let (down, up) = try MacShortcuts.events(for: action)
        #expect(down.type == .keyDown)
        #expect(up.type == .keyUp)
        for event in [down, up] {
            let key = try #require(NSEvent(cgEvent: event))
            #expect(key.keyCode == keyCode)
            #expect(key.modifierFlags.intersection([.control, .command, .shift, .option]).isEmpty)
        }
    }
}

@Test func updateVersionsCompareNumerically() {
    #expect(UpdateChecker.isNewer("0.6.10", than: "0.6.9"))
    #expect(UpdateChecker.isNewer("v0.7.0", than: "0.6.42"))
    #expect(UpdateChecker.isNewer("1.0", than: "0.9.9"))
    #expect(!UpdateChecker.isNewer("0.6.0", than: "0.6"))
    #expect(!UpdateChecker.isNewer("0.5.9", than: "0.6.0"))
    #expect(!UpdateChecker.isNewer("latest", than: "0.6.0"))
}

@Test @MainActor func backAndForwardSendCommandBrackets() throws {
    for (action, keyCode) in [(MacAction.back, 33), (.forward, 30)] {
        let (down, _) = try MacShortcuts.events(for: action)
        let key = try #require(NSEvent(cgEvent: down))
        #expect(key.keyCode == keyCode)
        #expect(key.modifierFlags.intersection([.control, .command, .shift, .option]) == .command)
    }
    #expect(MacAction.scrollUp.scrollDirection == 1 && MacAction.scrollDown.scrollDirection == -1)
    #expect(MacAction.back.scrollDirection == nil)
}

@Test @MainActor func scrollCurveDeceleratesWithoutLosingDistance() {
    let up = MacShortcuts.scrollDeltas(direction: 1)
    let down = MacShortcuts.scrollDeltas(direction: -1)
    #expect(up.count == 14)
    #expect(up.reduce(0, +) == 120)
    #expect(down.reduce(0, +) == -120)
    #expect(down == up.map { -$0 })
    #expect(up.allSatisfy { $0 > 0 })
    #expect(zip(up, up.dropFirst()).allSatisfy { $0.0 >= $0.1 })
    #expect(up[0] > up[up.count - 1])
}

@Test @MainActor func scrollCurveRoundsCumulativeDistanceAndHandlesEmptyInput() {
    #expect(MacShortcuts.scrollDeltas(direction: 1, pixels: 7, steps: 14).reduce(0, +) == 7)
    #expect(MacShortcuts.scrollDeltas(direction: -1, pixels: 121, steps: 14).reduce(0, +) == -121)
    #expect(MacShortcuts.scrollDeltas(direction: 1, pixels: 120, steps: 1) == [120])
    #expect(MacShortcuts.scrollDeltas(direction: 0).isEmpty)
    #expect(MacShortcuts.scrollDeltas(direction: 1, pixels: 0).isEmpty)
    #expect(MacShortcuts.scrollDeltas(direction: 1, steps: 0).isEmpty)
}

@Test @MainActor func scrollAccelerationBuildsCapsAndResets() {
    var acceleration = MacShortcuts.ScrollAcceleration()
    #expect(acceleration.multiplier(direction: -1, at: 1) == 1)
    #expect(acceleration.multiplier(direction: -1, at: 1.4) == 2)
    #expect(acceleration.multiplier(direction: -1, at: 1.8) == 3)
    #expect(acceleration.multiplier(direction: -1, at: 2.2) == 4)
    #expect(acceleration.multiplier(direction: -1, at: 2.6) == 5)
    #expect(acceleration.multiplier(direction: -1, at: 3) == 5)
    #expect(acceleration.multiplier(direction: 1, at: 3.3) == 1)
    #expect(acceleration.multiplier(direction: 1, at: 3.7) == 2)
    #expect(acceleration.multiplier(direction: 1, at: 4.6) == 1)
    #expect(acceleration.multiplier(direction: 1, at: 4.5) == 1)
}

@Test @MainActor func acceleratedScrollStillPreservesDistanceAndDirection() {
    for multiplier in 1...5 {
        let distance = Int32(120 * multiplier)
        let steps = 14 + 3 * (multiplier - 1)
        let down = MacShortcuts.scrollDeltas(direction: -1, pixels: distance, steps: steps)
        #expect(down.reduce(0, +) == -distance)
        #expect(down.allSatisfy { $0 <= 0 })
        #expect(zip(down, down.dropFirst()).allSatisfy { $0.0 <= $0.1 })
    }
}
