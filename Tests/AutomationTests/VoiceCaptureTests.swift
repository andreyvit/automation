import AVFoundation
import CoreAudio
import XCTest
@testable import Automation

final class VoiceCaptureTests: XCTestCase {
    private func mic(_ name: String, _ transport: UInt32) -> VoiceMicrophone {
        VoiceMicrophone(id: 1, name: name, transport: transport, inputStream: 2)
    }

    func testPrefersDisplayAndReevaluatesAfterDisconnect() {
        let mac = mic("MacBook Pro Microphone", kAudioDeviceTransportTypeBuiltIn)
        let display = mic("Studio Display Microphone", kAudioDeviceTransportTypeUSB)
        let airPods = mic("AirPods Pro", kAudioDeviceTransportTypeBluetooth)
        XCTAssertEqual(VoiceMicrophone.preferred([airPods, mac, display])?.name, display.name)
        XCTAssertEqual(VoiceMicrophone.preferred([airPods, mac])?.name, mac.name)
        XCTAssertNil(VoiceMicrophone.preferred([airPods]))
    }

    func testRejectsBluetoothEvenIfRenamedAndOtherInputs() {
        let inputs = [
            mic("Studio Display Microphone", kAudioDeviceTransportTypeBluetooth),
            mic("Studio Display", kAudioDeviceTransportTypeBluetoothLE),
            mic("Studio Display", kAudioDeviceTransportTypeVirtual),
            mic("USB Mic", kAudioDeviceTransportTypeUSB),
            mic("MacBook Pro Microphone", kAudioDeviceTransportTypeAggregate),
        ]
        XCTAssertNil(VoiceMicrophone.preferred(inputs))
        XCTAssertNil(VoiceMicrophone.preferred([]))
    }

    func testEnumeratesWithoutStartingCapture() throws {
        let inputs = try VoiceMicrophone.inputs()
        if let mic = VoiceMicrophone.preferred(inputs) {
            XCTAssertFalse(mic.name.isEmpty)
            XCTAssertGreaterThan(try mic.format().sampleRate, 0)
        }
    }

    func testPCM16LittleEndianAndPeak() throws {
        let audio = try buffer(rate: 16_000, frames: 4)
        let samples = try XCTUnwrap(audio.floatChannelData?[0])
        samples[0] = 0
        samples[1] = 0.5
        samples[2] = -0.25
        samples[3] = -1
        var bytes = Data()
        var peaks: [Float] = []
        let stream = try VoiceCaptureStream(format: audio.format, onAudio: { data, level in
            bytes.append(data)
            peaks.append(level)
        }, onError: { XCTFail($0) })
        stream.receive(audio.audioBufferList)
        stream.finish()
        XCTAssertEqual(Array(bytes), [0, 0, 0, 0x40, 0, 0xe0, 0, 0x80])
        XCTAssertEqual(peaks, [1])
    }

    func testStreamsBeforeStopAndDrainsResamplerExactlyOnce() throws {
        for rate in [48_000.0, 44_100.0] {
            let audio = try buffer(rate: rate, frames: AVAudioFrameCount(rate / 100))
            let first = DispatchSemaphore(value: 0)
            var bytes = Data()
            let stream = try VoiceCaptureStream(format: audio.format, onAudio: { data, peak in
                XCTAssertTrue((0...1).contains(peak))
                XCTAssertFalse(data.isEmpty)
                bytes.append(data)
                first.signal()
            }, onError: { XCTFail($0) })
            stream.receive(audio.audioBufferList)
            XCTAssertEqual(first.wait(timeout: .now() + 1), .success)
            for _ in 1..<10 { stream.receive(audio.audioBufferList) }
            stream.finish()
            XCTAssertEqual(bytes.count, 3200, accuracy: 2)
            let count = bytes.count
            stream.finish()
            stream.receive(audio.audioBufferList)
            stream.finish()
            XCTAssertEqual(bytes.count, count)
        }
    }

    func testFinishWaitsForPendingCallback() throws {
        let audio = try buffer(rate: 16_000, frames: 160)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let stream = try VoiceCaptureStream(format: audio.format, onAudio: { _, _ in
            started.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 2), .success)
        }, onError: { XCTFail($0) })
        stream.receive(audio.audioBufferList)
        XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
        DispatchQueue.global().async {
            stream.finish()
            finished.signal()
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 0.05), .timedOut)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 1), .success)
    }

    func testLostDeviceReportsOnceEvenIfStopAlsoFails() throws {
        let audio = try buffer(rate: 48_000, frames: 480)
        let lost = expectation(description: "Missing device")
        var errors: [String] = []
        let stream = try VoiceCaptureStream(format: audio.format, onAudio: { _, _ in
            XCTFail("Unexpected audio")
        }, onError: {
            errors.append($0)
            lost.fulfill()
        })
        stream.watch(VoiceMicrophone(id: 0, name: "Missing Mic", transport: kAudioDeviceTransportTypeBuiltIn,
                                     inputStream: kAudioObjectUnknown))
        wait(for: [lost], timeout: 2)
        stream.finish(stopStatus: kAudioHardwareBadDeviceError)
        XCTAssertEqual(errors.count, 1)
        XCTAssertTrue(errors.first?.contains("Missing Mic") == true)
    }

    func testErrorIsTerminal() throws {
        let audio = try buffer(rate: 48_000, frames: 480)
        var errors: [String] = []
        let stream = try VoiceCaptureStream(format: audio.format, onAudio: { _, _ in
            XCTFail("Audio delivered after format change")
        }, onError: { errors.append($0) })
        var changed = audio.audioBufferList.pointee
        changed.mBuffers.mNumberChannels = 2
        stream.receive(&changed)
        stream.receive(&changed)
        stream.receive(audio.audioBufferList)
        stream.finish()
        XCTAssertEqual(errors.count, 1)
    }

    private func buffer(rate: Double, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) { samples[i] = 0.5 }
        return buffer
    }
}
