import XCTest
@testable import AutomationMobileCore

final class AudioRoutingTests: XCTestCase {
    let phone = AudioPortDescriptor(uid: "p", name: "iPhone", kind: .builtInMic)
    let pods = AudioPortDescriptor(uid: "bt", name: "AirPods", kind: .bluetoothHFP)
    let stereo = AudioPortDescriptor(uid: "a2dp", name: "AirPods", kind: .bluetoothA2DP)
    let usb = AudioPortDescriptor(uid: "usb", name: "Receiver", kind: .usbAudio)
    let wired = AudioPortDescriptor(uid: "w", name: "Wired", kind: .headsetMic)
    let speaker = AudioRouteChoice.speaker

    func testFreshChoiceAndSplitProfile() {
        var routing = AudioRouting()
        let first = routing.update(inputs: [pods, phone], output: pods)
        XCTAssertEqual(first, .init(mic: phone, output: pods))
        XCTAssertTrue(first.useA2DP)
        XCTAssertFalse(AudioRouteChoice(mic: pods, output: pods).useA2DP)
        XCTAssertEqual(routing.update(inputs: [phone, pods], output: stereo), first)
        XCTAssertEqual(routing.update(inputs: [phone, pods, wired], output: stereo), .init(mic: wired, output: wired))
        XCTAssertEqual(routing.update(inputs: [phone, pods, wired, usb], output: wired), .init(mic: usb, output: wired))
    }

    func testOnlyUpgradeOrReplaceAffectedSide() {
        var routing = AudioRouting()
        routing.update(inputs: [pods, phone], output: stereo)
        let manual = AudioRouteChoice(mic: phone, output: speaker)
        routing.select(manual)
        XCTAssertEqual(routing.update(inputs: [phone, pods, usb], output: stereo), .init(mic: usb, output: speaker))
        XCTAssertEqual(routing.update(inputs: [phone, pods], output: speaker), manual)
        routing.select(.init(mic: pods, output: pods))
        XCTAssertEqual(routing.update(inputs: [pods, phone, usb], output: pods), .init(mic: usb, output: pods))
        XCTAssertEqual(routing.update(inputs: [usb, phone], output: speaker), .init(mic: usb, output: speaker))
    }

    func testUnusedLossAndProfileChangesDoNotUndoManualChoice() {
        var routing = AudioRouting()
        routing.update(inputs: [pods, phone, usb], output: pods)
        let manual = AudioRouteChoice(mic: phone, output: speaker)
        routing.select(manual)
        XCTAssertEqual(routing.update(inputs: [pods, phone], output: stereo), manual)
        XCTAssertEqual(routing.update(inputs: [phone], output: speaker), manual)
        XCTAssertEqual(routing.update(inputs: [phone], output: stereo), .init(mic: phone, output: stereo))
    }

    func testActiveSessionAndShortStopsNeverResetChoice() {
        var routing = AudioRouting()
        let start = Date()
        routing.setActive(true, now: start)
        routing.update(inputs: [phone, pods], output: pods)
        let manual = AudioRouteChoice(mic: pods, output: pods)
        routing.select(manual)
        routing.setActive(true, now: start.addingTimeInterval(2000))
        XCTAssertEqual(routing.update(inputs: [phone, pods], output: pods), manual)
        routing.setActive(false, now: start.addingTimeInterval(2100))
        routing.setActive(true, now: start.addingTimeInterval(2699))
        XCTAssertEqual(routing.update(inputs: [phone, pods], output: pods), manual)
        routing.setActive(false, now: start.addingTimeInterval(2700))
        routing.setActive(false, now: start.addingTimeInterval(3299))
        routing.setActive(true, now: start.addingTimeInterval(3300))
        XCTAssertEqual(routing.update(inputs: [phone, pods], output: pods), .init(mic: phone, output: pods))
    }

    func testCarAndEqualRank() {
        var routing = AudioRouting()
        let car = AudioPortDescriptor(uid: "car", name: "BMW", kind: .bluetoothHFP)
        let current = AudioRouteChoice(mic: car, output: car)
        XCTAssertEqual(routing.update(inputs: [car, phone], output: car), current)
        XCTAssertEqual(routing.update(inputs: [pods, phone, car], output: pods), current)
        XCTAssertFalse(current.useA2DP)
    }

    func testManualSpeakerDuringSilentPlayAllowsFirstActivation() {
        var routing = AudioRouting()
        var privacy = AudioOutputPrivacy()
        routing.setActive(true)
        privacy.select(stereo)
        XCTAssertFalse(privacy.allows(speaker))

        routing.selectManually(.init(mic: nil, output: speaker), privacy: &privacy)
        XCTAssertTrue(routing.manualSpeaker)
        XCTAssertTrue(privacy.allows(speaker))
    }

    func testPrivateLossBeforeFirstPlayReplyAndBetweenReplies() {
        var privacy = AudioOutputPrivacy()
        privacy.select(stereo)
        XCTAssertFalse(privacy.allows(speaker))
        XCTAssertFalse(privacy.allows(nil))
        XCTAssertTrue(privacy.allows(pods))
        privacy.observe(speaker)
        XCTAssertFalse(privacy.allows(speaker))
        privacy.select(speaker)
        XCTAssertTrue(privacy.allows(speaker))
    }

    func testCategoryAndEngineFallbackCannotReleaseUSBPrivacy() {
        var privacy = AudioOutputPrivacy()
        privacy.observe(usb)
        XCTAssertTrue(privacy.allows(usb))
        privacy.observe(nil)
        privacy.observe(speaker)
        XCTAssertFalse(privacy.allows(speaker))
        XCTAssertTrue(privacy.allows(stereo))
        privacy.select(speaker)
        XCTAssertTrue(privacy.allows(speaker))
    }

    func testUSBOutputRequiresActualPlaybackEvidence() {
        var routing = AudioRouting()
        XCTAssertEqual(routing.update(inputs: [phone, usb], output: speaker), .init(mic: usb, output: speaker))
        XCTAssertEqual(routing.update(inputs: [phone, usb], output: usb), .init(mic: usb, output: usb))
        XCTAssertEqual(routing.update(inputs: [phone, usb, pods], output: usb), .init(mic: usb, output: usb))
    }
}
