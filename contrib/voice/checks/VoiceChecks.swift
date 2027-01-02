import AVFoundation
import Dispatch
import Speech
import Testing
import os
@testable import MCVoice

enum VoiceChecks {
    private final class Probe: SFSpeechAudioBufferRecognitionRequest {
        let deliver: @Sendable () -> Void
        init(_ deliver: @escaping @Sendable () -> Void) {
            self.deliver = deliver
            super.init()
        }
        override func append(_ audioPCMBuffer: AVAudioPCMBuffer) { deliver() }
    }

    private static func monoFloatBuffer(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let capacity = AVAudioFrameCount(max(samples.count, 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let data = try #require(buffer.floatChannelData?[0])
        for (i, value) in samples.enumerated() { data[i] = value }
        return buffer
    }

    @Test static func accessFollowsBothCurrentDecisions() {
        let speech: [SFSpeechRecognizerAuthorizationStatus] = [.authorized, .notDetermined, .denied, .restricted]
        let microphone: [AVAuthorizationStatus] = [.authorized, .notDetermined, .denied, .restricted]
        for recognition in speech {
            for recording in microphone {
                let access = VoiceInput.Access(speech: recognition, mic: recording)
                #expect((access == .granted) == (recognition == .authorized && recording == .authorized))
                let needsConsent = recognition == .notDetermined
                    || (recognition == .authorized && recording == .notDetermined)
                #expect((access == .prompt) == needsConsent)
            }
        }
        let afterSettings = [AVAuthorizationStatus.denied, .authorized, .restricted, .authorized]
        #expect(afterSettings.map { VoiceInput.Access(speech: .authorized, mic: $0) }
            == [.denied, .granted, .denied, .granted])
    }

    @Test static func replacingARequestDoesNotBlockOnDelivery() throws {
        let tap = VoiceInput.RequestHolder()
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let delivered = OSAllocatedUnfairLock(initialState: [Int]())
        let old = Probe {
            started.signal()
            #expect(resume.wait(timeout: .now() + 3) == .success)
            delivered.withLock { $0.append(1) }
        }
        let current = Probe { delivered.withLock { $0.append(2) } }
        let buffer = try monoFloatBuffer([0.3])
        tap.append(buffer)
        tap.set(old)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do { tap.append(try monoFloatBuffer([0.5])) }
            catch { Issue.record(error) }
        }
        try #require(started.wait(timeout: .now() + 3) == .success)
        tap.set(current)
        tap.append(buffer)
        tap.set(nil)
        tap.append(buffer)
        resume.signal()
        try #require(finished.wait(timeout: .now() + 3) == .success)
        #expect(delivered.withLock { $0 } == [2, 1])
    }

    @Test static func stopReleasesTheRequest() throws {
        let tap = VoiceInput.RequestHolder()
        weak var held: Probe?
        do {
            let probe = Probe { Issue.record("A stopped tap must not deliver any buffers.") }
            held = probe
            tap.set(probe)
        }
        #expect(held != nil)
        tap.set(nil)
        #expect(held == nil)
        tap.append(try monoFloatBuffer([]))
    }

    @Test static func peakAmplitudeMeasuresFloatAndIgnoresNonFloatOrEmptyBuffers() throws {
        let buffer = try monoFloatBuffer([0.1, -0.75, 0.5, -0.25])
        #expect(abs(VoiceInput.RequestHolder.peakAmplitude(of: buffer) - 0.75) < 0.0001)

        buffer.frameLength = 0
        #expect(VoiceInput.RequestHolder.peakAmplitude(of: buffer) == 0)

        let silent = try monoFloatBuffer(Array(repeating: 0, count: 8))
        #expect(VoiceInput.RequestHolder.peakAmplitude(of: silent) == 0)

        let interleaved = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 2, interleaved: true)
        )
        let stereo = try #require(AVAudioPCMBuffer(pcmFormat: interleaved, frameCapacity: 3))
        stereo.frameLength = 3
        let stereoSamples = try #require(stereo.floatChannelData?[0])
        // Channel 0 samples sit at stride-2 offsets (0, 2, 4); channel 1 sits at 1, 3, 5.
        stereoSamples[0] = 0.1
        stereoSamples[1] = 0.9
        stereoSamples[2] = -0.6
        stereoSamples[3] = 0.9
        stereoSamples[4] = 0.2
        stereoSamples[5] = 0.9
        #expect(abs(VoiceInput.RequestHolder.peakAmplitude(of: stereo) - 0.6) < 0.0001)

        let int16Format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let int16Buffer = try #require(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 4))
        int16Buffer.frameLength = 4
        #expect(VoiceInput.RequestHolder.peakAmplitude(of: int16Buffer) == 0)
    }
}
