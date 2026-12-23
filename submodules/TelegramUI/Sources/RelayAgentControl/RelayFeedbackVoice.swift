import AccountContext
import AVFoundation
import Foundation
import MattermostSyncCore
import SwiftSignalKit
import TelegramAudio
import UIKit

/// A short local recording owned by a single confirmation dialog. There is
/// no upload, chat post, transcription or durable draft at this layer.
final class RelayFeedbackVoice {
    private let context: AccountContext
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var temporary: URL?
    private var audio: Disposable?
    private var ticks: Foundation.Timer?
    private var request = 0
    private var disposed = false
    private(set) var data: Data?
    private(set) var duration: TimeInterval = 0
    private(set) var preparing = false
    private(set) var recording = false
    private(set) var playing = false
    private var background: NSObjectProtocol?
    private var interruption: NSObjectProtocol?
    var changed: ((String?) -> Void)?

    // Only the main app owns this directory. The first alert after a restart
    // removes incomplete drafts left by a crash, never a second live alert.
    private static let drafts: URL = {
        let files = FileManager.default
        let path = files.temporaryDirectory.appendingPathComponent("relay-feedback-voice", isDirectory: true)
        if let items = try? files.contentsOfDirectory(at: path, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "m4a"
                && UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil {
                try? files.removeItem(at: item)
            }
        }
        return path
    }()

    init(context: AccountContext) {
        self.context = context
        _ = Self.drafts
        self.background = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stop()
        }
        self.interruption = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            if let self, self.recording || self.playing { self.stop() }
        }
    }

    var busy: Bool { self.preparing || self.recording }

    func record() {
        guard !self.disposed, !self.busy, self.data == nil else { return }
        guard self.context.sharedContext.callManager?.hasActiveCall != true else {
            self.changed?("call")
            return
        }
        self.request += 1
        let key = self.request
        self.preparing = true
        self.changed?(nil)
        self.requestPermission { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self, self.request == key, !self.disposed else { return }
                guard allowed else { self.reset(error: "permission"); return }
                self.activateWhenActive(key, retry: 5)
            }
        }
    }

    private func activateWhenActive(_ key: Int, retry: Int) {
        guard self.request == key, self.preparing, !self.disposed else { return }
        // iOS may report the grant just before it returns focus to the app.
        if UIApplication.shared.applicationState == .inactive, retry > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.activateWhenActive(key, retry: retry - 1)
            }
            return
        }
        guard UIApplication.shared.applicationState == .active else { self.stop(); return }
        guard self.context.sharedContext.callManager?.hasActiveCall != true else { self.reset(error: "call"); return }
        self.activate(key, recording: true)
    }

    private func requestPermission(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: completion)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(completion)
        }
    }

    func play() {
        guard !self.disposed, !self.busy, self.data != nil else { return }
        if self.playing { self.stop(); return }
        guard self.context.sharedContext.callManager?.hasActiveCall != true else {
            self.changed?("call")
            return
        }
        self.request += 1
        self.preparing = true
        self.changed?(nil)
        self.activate(self.request, recording: false)
    }

    private func activate(_ key: Int, recording: Bool) {
        let type: ManagedAudioSessionType = recording
            ? .voiceMessageRecording(beginWithTone: false, pauseMusicOnRecording: true)
            : .play(mixWithOthers: false)
        self.audio = self.context.sharedContext.mediaManager.audioSession.push(audioSessionType: type, activate: { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.request == key, !self.disposed, self.preparing else { return }
                guard UIApplication.shared.applicationState == .active else { self.stop(); return }
                guard self.context.sharedContext.callManager?.hasActiveCall != true else { self.reset(error: "call"); return }
                self.preparing = false
                do {
                    if recording {
                        try self.beginCapture()
                    } else if let data = self.data {
                        let player = try AVAudioPlayer(data: data)
                        self.player = player
                        self.playing = player.play()
                        if !self.playing { self.reset(error: "play"); return }
                    }
                    self.changed?(nil)
                    self.ticks = Foundation.Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.tick() }
                } catch {
                    self.reset(error: recording ? "record" : "play")
                }
            }
        }, deactivate: { [weak self] _ in
            DispatchQueue.main.async {
                if let self, self.request == key { self.stop() }
            }
            return .complete()
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            if let self, self.request == key, self.preparing { self.reset(error: "audio") }
        }
    }

    private func beginCapture() throws {
        try FileManager.default.createDirectory(at: Self.drafts, withIntermediateDirectories: true)
        let url = Self.drafts.appendingPathComponent("\(UUID().uuidString).m4a")
        self.temporary = url
        let recorder = try AVAudioRecorder(url: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000
        ])
        self.recorder = recorder
        guard recorder.prepareToRecord() else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        guard recorder.record(forDuration: 60) else { throw CocoaError(.fileWriteUnknown) }
        self.recording = true
    }

    private func tick() {
        if let recorder = self.recorder, self.recording {
            if !recorder.isRecording { self.stop(); return }
            self.duration = recorder.currentTime
        } else if self.playing && self.player?.isPlaying != true {
            self.stop()
            return
        }
        self.changed?(nil)
    }

    var timerText: String {
        let value = Int(min(60, max(0, self.playing ? self.player?.currentTime ?? 0 : self.duration)).rounded(.down))
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    func stop() {
        guard self.recording || self.playing || self.preparing else { return }
        if self.recording {
            self.recorder?.stop()
            guard let url = self.temporary, let data = try? Data(contentsOf: url),
                  !data.isEmpty, data.count <= AgentDialogFeedback.maxVoiceBytes,
                  let probe = try? AVAudioPlayer(data: data), probe.duration >= 0.35, probe.duration <= 61 else {
                self.duration = 0
                self.reset(error: "record")
                return
            }
            self.duration = probe.duration
            self.data = data
        }
        self.reset()
    }

    func discard() {
        self.data = nil
        self.duration = 0
        self.reset()
    }

    private func reset(error: String? = nil) {
        self.request += 1
        self.ticks?.invalidate()
        self.ticks = nil
        self.recorder?.stop()
        self.recorder = nil
        self.player?.stop()
        self.player = nil
        if let url = self.temporary { try? FileManager.default.removeItem(at: url) }
        self.temporary = nil
        self.preparing = false
        self.recording = false
        self.playing = false
        self.audio?.dispose()
        self.audio = nil
        self.changed?(error)
    }

    func close() {
        self.disposed = true
        self.changed = nil
        self.discard()
    }

    deinit {
        if let background = self.background { NotificationCenter.default.removeObserver(background) }
        if let interruption = self.interruption { NotificationCenter.default.removeObserver(interruption) }
        self.close()
    }
}
