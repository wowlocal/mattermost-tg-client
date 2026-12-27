import AVFoundation
import Foundation
import LiveKit
import RelayCallsCore

/// A test aid (debug builds only; the app sets `RelayRoomEngine.debugMicrophoneFile` from
/// `RELAY_DEBUG_CALLS_MIC_FILE`): an audio file (WAV, CAF, M4A…) played into the call's microphone once the
/// microphone is published, so a simulator can talk to an agent with recorded speech. It goes through LiveKit's app
/// audio input (`AudioManager.shared.mixer.capture(appAudio:)`), mixed with the real microphone, or alone when the
/// audio device is off (`RELAY_DEBUG_CALLS_NO_AUDIO_DEVICE=1`, LiveKit's manual rendering mode).
enum RelayDebugMicrophoneFile {
    /// Input frames per scheduled buffer: 100 ms, which LiveKit's converter (10240 frames out) takes at any rate up to
    /// 96 kHz in.
    private static let chunkSeconds = 0.1

    static func play(url: URL, delay: TimeInterval) {
        Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            do {
                let file = try AVAudioFile(forReading: url)
                let format = file.processingFormat
                let chunkFrames = AVAudioFrameCount(max(1, (format.sampleRate * self.chunkSeconds).rounded()))
                var buffers = 0
                while file.framePosition < file.length {
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
                        break
                    }
                    try file.read(into: buffer, frameCount: chunkFrames)
                    if buffer.frameLength == 0 {
                        break
                    }
                    AudioManager.shared.mixer.capture(appAudio: buffer)
                    buffers += 1
                }
                RelayCallsLog.log("engine: debug microphone file \(url.lastPathComponent) scheduled (\(String(format: "%.1f", Double(file.length) / format.sampleRate)) s, \(buffers) buffers)")
            } catch {
                RelayCallsLog.log("engine: debug microphone file \(url.path) failed: \(error)")
            }
        }
    }
}
