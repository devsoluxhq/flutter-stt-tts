import AVFoundation
import Foundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// Device mutations run on a private serial queue. The input tap only copies
/// into a fixed pool; conversion and utterance assembly run on another queue.
public final class SttTtsAudioDevicePlugin: NSObject, FlutterPlugin {
    private let control = DispatchQueue(label: "dev.stttts.audio.control", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playerRate: Double = 16000
    private var capture: CaptureSession?
    private var tapInstalled = false
    private var captureDeadline: DispatchWorkItem?
    private var playback: Playback?
    private var playbackWatchdog: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var opening = false
    private var detached = false

    public static func register(with registrar: FlutterPluginRegistrar) {
        #if os(iOS)
        let messenger = registrar.messenger()
        #else
        let messenger = registrar.messenger
        #endif
        let channel = FlutterMethodChannel(name: "stt_tts_audio_device", binaryMessenger: messenger)
        let instance = SttTtsAudioDevicePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        #if os(iOS)
        // iOS only delivers detachFromEngine to a published plugin instance.
        registrar.publish(instance)
        #else
        // macOS has no FlutterPlugin detach callback. Flutter clears published
        // objects during engine teardown, even when a permission callback still
        // holds the method delegate alive; this sentinel closes that lifetime.
        registrar.publish(EngineLifetime {
            instance.engineDetached()
        })
        #endif
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let reply = Reply(result)
        if call.method == "open" {
            control.async { self.requestOpen(reply) }
            return
        }
        control.async {
            do {
                switch call.method {
                case "startRecording": try self.startRecording(call.arguments, reply)
                case "stopRecording": self.stopRecording(reply, discard: false)
                case "cancelRecording": self.stopRecording(reply, discard: true)
                case "play": try self.play(call.arguments, reply)
                case "stop": self.stopPlayback(); reply.success(nil)
                case "dispose": self.disposeDevice(reply)
                default: reply.success(FlutterMethodNotImplemented)
                }
            } catch let NativeFailure.code(code) {
                reply.failure(code)
            } catch {
                reply.failure("deviceUnavailable")
            }
        }
    }

    private func requestOpen(_ reply: Reply) {
        guard !detached else { reply.failure("closed"); return }
        guard engine == nil, !opening else { reply.failure("busy"); return }
        guard let usage = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            reply.failure("permissionDenied"); return
        }
        opening = true
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: finishOpen(reply)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                self.control.async {
                    if self.detached { self.opening = false; reply.failure("closed") }
                    else if allowed { self.finishOpen(reply) }
                    else { self.opening = false; reply.failure("permissionDenied") }
                }
            }
        default: opening = false; reply.failure("permissionDenied")
        }
    }

    private func finishOpen(_ reply: Reply) {
        defer { opening = false }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
            #endif
            let audioEngine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            audioEngine.attach(node)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
                throw NativeFailure.code("deviceUnavailable")
            }
            audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
            audioEngine.prepare()
            try audioEngine.start()
            engine = audioEngine
            player = node
            playerRate = 16000
            let watchdog = DispatchSource.makeTimerSource(queue: control)
            watchdog.schedule(deadline: .distantFuture)
            watchdog.setEventHandler { [weak self] in
                guard let owner = self, let pending = owner.playback,
                      DispatchTime.now().uptimeNanoseconds >= pending.deadline.uptimeNanoseconds else { return }
                owner.stopPlayback(error: "playbackFailed")
            }
            watchdog.resume()
            playbackWatchdog = watchdog
            observers.append(NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
            ) { [weak self] _ in
                guard let owner = self else { return }
                owner.control.async { owner.interrupted() }
            })
            #if os(iOS)
            observers.append(NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
            ) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      raw == AVAudioSession.InterruptionType.began.rawValue,
                      let owner = self else { return }
                owner.control.async { owner.interrupted() }
            })
            #endif
            reply.success(["captureSampleRate": 16000, "maxPlaybackSamples": 192000])
        } catch {
            engine?.stop()
            engine = nil
            player = nil
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            #endif
            reply.failure("deviceUnavailable")
        }
    }

    private func startRecording(_ arguments: Any?, _ reply: Reply) throws {
        guard let audioEngine = engine else { throw NativeFailure.code("closed") }
        guard capture == nil, playback == nil else { throw NativeFailure.code("busy") }
        guard let args = arguments as? [String: Any], let maximum = args["maxSamples"] as? Int,
              (1...480000).contains(maximum) else { throw NativeFailure.code("invalidArgument") }
        let source = audioEngine.inputNode.outputFormat(forBus: 0)
        guard source.commonFormat == .pcmFormatFloat32,
              (8000...192000).contains(source.sampleRate),
              (1...8).contains(source.channelCount) else { throw NativeFailure.code("deviceUnavailable") }
        let session = try CaptureSession(format: source, maximum: maximum)
        session.onTerminal = { [weak self, weak session] in
            guard let owner = self, let session = session else { return }
            owner.control.async {
                if owner.capture === session { owner.removeTap() }
            }
        }
        capture = session
        audioEngine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: source) { buffer, _ in
            session.accept(buffer)
        }
        tapInstalled = true
        do {
            if !audioEngine.isRunning { try audioEngine.start() }
        } catch {
            removeTap()
            capture = nil
            session.finish(discard: true) { _, _ in }
            throw NativeFailure.code("captureFailed")
        }
        let deadline = DispatchWorkItem { [weak self, weak session] in
            guard let owner = self, let session = session, owner.capture === session else { return }
            owner.removeTap()
            session.halt()
        }
        captureDeadline = deadline
        control.asyncAfter(deadline: .now() + Double(maximum) / 16000, execute: deadline)
        reply.success(nil)
    }

    private func removeTap() {
        captureDeadline?.cancel()
        captureDeadline = nil
        if tapInstalled { engine?.inputNode.removeTap(onBus: 0); tapInstalled = false }
    }

    private func stopRecording(_ reply: Reply, discard: Bool) {
        guard let session = capture else {
            if discard { reply.success(nil) } else { reply.failure("busy") }
            return
        }
        removeTap()
        // Keep the capture lease until every bounded queued conversion drains.
        session.finish(discard: discard) { samples, failed in
            self.control.async {
                if self.capture === session { self.capture = nil }
                if discard { reply.success(nil) }
                else if failed { reply.failure("captureFailed") }
                else {
                    let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
                    reply.success(FlutterStandardTypedData(float32: data))
                }
            }
        }
    }

    private func play(_ arguments: Any?, _ reply: Reply) throws {
        guard let audioEngine = engine, let node = player else { throw NativeFailure.code("closed") }
        guard playback == nil, capture == nil else { throw NativeFailure.code("busy") }
        guard let args = arguments as? [String: Any], let rate = args["sampleRate"] as? Int,
              let request = args["requestId"] as? Int,
              let data = args["samples"] as? FlutterStandardTypedData,
              data.type == .float32, (8000...192000).contains(rate), request >= 0,
              data.data.count > 0, data.data.count % MemoryLayout<Float>.size == 0 else {
            throw NativeFailure.code("invalidArgument")
        }
        let count = data.data.count / MemoryLayout<Float>.size
        guard count <= min(rate, 192000),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let target = buffer.floatChannelData?[0] else { throw NativeFailure.code("invalidArgument") }
        buffer.frameLength = AVAudioFrameCount(count)
        data.data.withUnsafeBytes { source in
            if let base = source.baseAddress { memcpy(target, base, data.data.count) }
        }
        for index in 0..<count {
            guard target[index].isFinite, abs(target[index]) <= 1 else { throw NativeFailure.code("invalidArgument") }
        }
        if playerRate != Double(rate) {
            node.stop()
            audioEngine.disconnectNodeOutput(node)
            audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
            playerRate = Double(rate)
        }
        if !audioEngine.isRunning { try audioEngine.start() }
        let deadline = DispatchTime.now() + Double(count) / Double(rate) + 3
        let pending = Playback(request, reply, buffer, deadline)
        playback = pending
        playbackWatchdog?.schedule(deadline: deadline)
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak pending] _ in
            guard let owner = self, let pending = pending else { return }
            // Never call stop() on the real-time completion callback: Apple
            // documents that stopping inside that callback can deadlock.
            owner.control.async {
                if owner.playback === pending {
                    owner.playback = nil
                    owner.playbackWatchdog?.schedule(deadline: .distantFuture)
                    pending.reply.success(nil)
                }
            }
        }
        node.play()
    }

    private func stopPlayback(error: String? = nil) {
        let pending = playback
        playback = nil // Fence callbacks before the player unschedules buffers.
        playbackWatchdog?.schedule(deadline: .distantFuture)
        player?.stop()
        if let error = error { pending?.reply.failure(error) }
        else { pending?.reply.success(nil) }
    }

    private func interrupted() {
        guard engine != nil else { return }
        stopPlayback(error: "playbackFailed")
        removeTap()
        capture?.fail()
    }

    private func disposeDevice(_ reply: Reply?) {
        stopPlayback()
        removeTap()
        let session = capture
        let close = {
            self.control.async {
                self.capture = nil
                self.engine?.stop()
                if let node = self.player { self.engine?.detach(node) }
                self.engine = nil
                self.player = nil
                self.playbackWatchdog?.cancel()
                self.playbackWatchdog = nil
                self.observers.forEach(NotificationCenter.default.removeObserver)
                self.observers.removeAll()
                #if os(iOS)
                do {
                    try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
                    reply?.success(nil)
                } catch { reply?.failure("cleanupFailed") }
                #else
                reply?.success(nil)
                #endif
            }
        }
        if let session = session { session.finish(discard: true) { _, _ in close() } }
        else { close() }
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        engineDetached()
    }

    private func engineDetached() {
        control.async { self.detached = true; self.disposeDevice(nil) }
    }
}

private enum NativeFailure: Error { case code(String) }

private final class EngineLifetime: NSObject {
    private let closing: () -> Void
    init(_ closing: @escaping () -> Void) { self.closing = closing }
    deinit { closing() }
}

private final class Reply {
    private let callback: FlutterResult
    private let lock = NSLock()
    private var completed = false
    init(_ callback: @escaping FlutterResult) { self.callback = callback }
    func success(_ value: Any?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        lock.unlock()
        DispatchQueue.main.async { self.callback(value) }
    }
    func failure(_ code: String) {
        success(FlutterError(code: code, message: "Native audio operation failed.", details: nil))
    }
}

private final class Playback {
    let id: Int
    let reply: Reply
    let buffer: AVAudioPCMBuffer
    let deadline: DispatchTime
    init(_ id: Int, _ reply: Reply, _ buffer: AVAudioPCMBuffer, _ deadline: DispatchTime) {
        self.id = id; self.reply = reply; self.buffer = buffer; self.deadline = deadline
    }
}

private final class CaptureSession {
    private let queue = DispatchQueue(label: "dev.stttts.audio.capture", qos: .userInitiated)
    private let poolLock = NSLock()
    private let faultGate = DispatchSemaphore(value: 1)
    private var pool: [AVAudioPCMBuffer]
    private var accepting = true
    private let converter: AVAudioConverter
    private let converted: AVAudioPCMBuffer
    private var samples: [Float]
    private var count = 0
    private var failed = false
    private var finished = false
    private var terminalSent = false
    var onTerminal: (() -> Void)?

    init(format: AVAudioFormat, maximum: Int) throws {
        guard let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target,
                frameCapacity: AVAudioFrameCount(ceil(4096 * 16000 / format.sampleRate) + 128)) else {
            throw NativeFailure.code("captureFailed")
        }
        var buffers: [AVAudioPCMBuffer] = []
        for _ in 0..<8 {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
                throw NativeFailure.code("captureFailed")
            }
            buffers.append(buffer)
        }
        self.pool = buffers
        self.converter = converter
        self.converted = output
        self.samples = [Float](repeating: 0, count: maximum)
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
    }

    /// No waiting, resampling, channel messages, or sample-array allocation on
    /// the audio tap. Eight reusable buffers bound pending conversion work.
    func accept(_ source: AVAudioPCMBuffer) {
        guard poolLock.try() else { fail(); return }
        guard accepting else { poolLock.unlock(); return }
        guard source.frameLength <= 4096, let destination = pool.popLast() else {
            poolLock.unlock(); fail(); return
        }
        destination.frameLength = source.frameLength
        let sourceList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: source.audioBufferList))
        let destinationList = UnsafeMutableAudioBufferListPointer(destination.mutableAudioBufferList)
        var copied = sourceList.count == destinationList.count
        if copied {
            for index in 0..<sourceList.count {
                guard let from = sourceList[index].mData, let to = destinationList[index].mData,
                      sourceList[index].mDataByteSize <= destinationList[index].mDataByteSize else {
                    copied = false; break
                }
                memcpy(to, from, Int(sourceList[index].mDataByteSize))
            }
        }
        if !copied {
            pool.append(destination)
            poolLock.unlock()
            fail()
            return
        }
        // Enqueue before releasing this lock; finish() takes the same lock, so
        // its terminal drain is ordered after every accepted tap buffer.
        queue.async {
            if !self.failed && !self.finished { self.convert(destination) }
            self.poolLock.lock()
            self.pool.append(destination)
            self.poolLock.unlock()
        }
        poolLock.unlock()
    }

    func fail() {
        // At most one failure notification is outstanding from the tap, even
        // during sustained contention/overrun. The tap never waits for this.
        guard faultGate.wait(timeout: .now()) == .success else { return }
        queue.async {
            defer { self.faultGate.signal() }
            guard !self.finished else { return }
            self.failed = true
            self.terminal()
        }
    }

    private func convert(_ input: AVAudioPCMBuffer?) {
        var supplied = false
        while !failed && count < samples.count {
            converted.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, inputStatus in
                if let input = input, !supplied {
                    supplied = true
                    inputStatus.pointee = .haveData
                    return input
                }
                inputStatus.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            if error != nil || status == .error { failed = true; terminal(); return }
            guard let values = converted.floatChannelData?[0] else { failed = true; terminal(); return }
            let available = min(Int(converted.frameLength), samples.count - count)
            for index in 0..<available {
                guard values[index].isFinite else { failed = true; terminal(); return }
                // A high-quality resampler can overshoot slightly at a peak.
                samples[count] = max(-1, min(1, values[index]))
                count += 1
            }
            if count == samples.count { terminal(); return }
            if status != .haveData || converted.frameLength == 0 { return }
        }
    }

    private func terminal() {
        poolLock.lock()
        accepting = false
        poolLock.unlock()
        if !terminalSent { terminalSent = true; onTerminal?() }
    }

    func halt() {
        poolLock.lock()
        accepting = false
        poolLock.unlock()
    }

    func finish(discard: Bool, completion: @escaping ([Float], Bool) -> Void) {
        poolLock.lock()
        accepting = false
        queue.async {
            if !self.finished {
                if !discard && !self.failed { self.convert(nil) }
                self.finished = true
            }
            completion(discard ? [] : Array(self.samples.prefix(self.count)), self.failed)
        }
        poolLock.unlock()
    }
}
