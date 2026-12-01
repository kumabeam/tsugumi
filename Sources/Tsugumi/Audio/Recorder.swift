import AVFoundation
import QuartzCore
import ScreenCaptureKit

/// 録音中の音量。最大振幅（0〜1）
struct AudioLevels: Equatable {
    var system: Float = 0
    var mic: Float = 0

    /// 聞こえる音が入っているか（最大振幅 -46dB くらいより上）
    var hasSound: Bool { max(system, mic) > 0.005 }

    /// 表示用。-60dB を 0、0dB を 1 にした目盛り
    static func meter(_ peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        return max(0, min(1, 1 + Double(20 * log10(peak)) / 60))
    }

    /// メーターの幅（48 px）で見て同じに描かれるか
    func looksSame(as other: AudioLevels) -> Bool {
        Self.step(system) == Self.step(other.system) && Self.step(mic) == Self.step(other.mic)
    }

    private static func step(_ peak: Float) -> Int {
        peak > 0.005 ? Int((Self.meter(peak) * 48).rounded()) : -1
    }
}

/// Mac から出ている音とマイクを同時に録る。
/// 仮想オーディオデバイスも出力先の切り替えも要らない（ScreenCaptureKit が OS から直接受け取る）。
/// 一時停止しても同じファイルに書き続ける。止めていた間は詰めるので、ファイル上の位置がそのまま録音の経過時間になる。
/// 内部の状態は専用の直列キューの上でだけ触る（だから @unchecked Sendable）。
/// 例外は system / mic の2つで、start() で一度だけ作ってからは差し替えない（takeLevels が主スレッドから読む）。
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let systemFile = "system.wav"
    static let micFile = "mic.wav"

    /// 自分で止めていないのに取り込みが止まったとき（スリープ・画面のロック・権限の取り消しなど）に、主スレッドで呼ばれる。
    /// そこまでの音声はファイルに書き終えてあり、resume() で続きを録れる。渡すのは録れている長さ（秒）
    var onInterrupted: ((Error, TimeInterval) -> Void)?
    /// 最初に書き込みに失敗したとき、主スレッドで1回だけ呼ばれる（録音は続く）。
    var onWriteError: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "io.github.kumabeam.tsugumi.recorder")
    private let discardQueue = DispatchQueue(label: "io.github.kumabeam.tsugumi.recorder.video")
    private var stream: SCStream?
    private var system: TrackWriter?
    private var mic: TrackWriter?
    /// 今の区切り（開始か再開から次の一時停止まで）の基準時刻と、そのときの実時刻
    private var origin: CMTime?
    private var wallStart: CFTimeInterval = 0
    /// 届いた音を書く区切りの最中か。一時停止中に遅れて届いた音は捨てる
    private var capturing = false
    private var finished = false
    private var writeError: Error?
    private let mutedFlag = Locked(false)

    /// マイクのミュート。true の間は自分のトラックを無音で書く（相手の音はそのまま）
    var isMuted: Bool {
        get { mutedFlag.withValue { $0 } }
        set { mutedFlag.withValue { $0 = newValue } }
    }

    /// - Parameter microphoneID: 使うマイク。nil なら macOS の「サウンド」設定で選ばれているもの
    func start(folder: URL, microphoneID: String? = nil) async throws {
        system = try TrackWriter(url: folder.appendingPathComponent(Self.systemFile))
        mic = try TrackWriter(url: folder.appendingPathComponent(Self.micFile))
        try await beginCapture(microphoneID: microphoneID)
    }

    /// 取り込みを止めて、ここまでの音をファイルに書き切る。ファイルは開いたまま。返すのは録れている長さ（秒）
    @discardableResult
    func pause() async -> TimeInterval {
        let current = await onQueue { () -> SCStream? in
            let current = self.stream
            self.stream = nil
            return current
        }
        if let current { await Self.stopCapture(current) }
        return await onQueue { self.sealSegment() }
    }

    /// 取り込みを止める。スリープをまたぐと返ってこないことがあり得るので、待つのは 5 秒まで
    /// （待ち続けると、後に続く一時停止・再開・停止・終了がすべて止まる）
    private static func stopCapture(_ stream: SCStream) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = Locked(false)
            let finish = {
                let first = resumed.withValue { done in defer { done = true }; return !done }
                if first { continuation.resume() }
            }
            Task {
                try? await stream.stopCapture()
                finish()
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                finish()
            }
        }
    }

    /// 書き込みを続けている最中か。再開の直後に取り込みが止まっていないかを確かめる
    var isCapturing: Bool {
        get async { await onQueue { self.capturing && !self.finished } }
    }

    /// 一時停止から続きを録る。始められなければ一時停止のまま
    func resume(microphoneID: String? = nil) async throws {
        try await beginCapture(microphoneID: microphoneID)
    }

    private func beginCapture(microphoneID: String?) async throws {
        // 取り込みを始める前に今の取り込みとして登録する。届いた音も止まった合図も、この取り込みのものだけ受ける
        let stream = try await Self.makeStream(
            microphoneID: microphoneID, delegate: self, output: self, queue: queue, discardQueue: discardQueue
        )
        await onQueue {
            // 2トラックの終わりを揃え、その位置から続きを書く
            let frames = max(self.system?.wav.frames ?? 0, self.mic?.wav.frames ?? 0)
            self.system?.beginSegment(at: frames)
            self.mic?.beginSegment(at: frames)
            self.origin = nil
            self.capturing = true
            self.stream = stream
        }
        do {
            try await stream.startCapture()
        } catch {
            await onQueue {
                if self.stream === stream {
                    self.stream = nil
                    self.capturing = false
                }
            }
            throw error
        }
        // 始めている間に一時停止や停止が来ていたら（stream は外されている）、この取り込みは使わない
        let keep = await onQueue { self.stream === stream }
        if !keep { await Self.stopCapture(stream) }
    }

    /// Mac から出る音とマイクを受け取る取り込みを始める。録音と、録音前の音量表示の両方で使う。
    /// - Parameter discardQueue: 映像（使わない）を受け取って捨てるキュー
    static func startStream(
        microphoneID: String?, delegate: SCStreamDelegate, output: SCStreamOutput,
        queue: DispatchQueue, discardQueue: DispatchQueue
    ) async throws -> SCStream {
        let stream = try await makeStream(
            microphoneID: microphoneID, delegate: delegate, output: output, queue: queue, discardQueue: discardQueue
        )
        try await stream.startCapture()
        return stream
    }

    /// 取り込みを組み立てる（まだ始めない）
    private static func makeStream(
        microphoneID: String?, delegate: SCStreamDelegate, output: SCStreamOutput,
        queue: DispatchQueue, discardQueue: DispatchQueue
    ) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw TsugumiError.message("ディスプレイが見つかりません")
        }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        configuration.captureMicrophone = true
        if let microphoneID { configuration.microphoneCaptureDeviceID = microphoneID }
        // 映像は使わないので最小にする（音声だけの指定はできない）
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: delegate)
        try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: queue)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: discardQueue)
        return stream
    }

    /// 直近の音量（相手 = Mac から出た音、自分 = マイク）。0.1 秒おきに読む前提
    func takeLevels() -> AudioLevels {
        AudioLevels(system: system?.takePeak() ?? 0, mic: mic?.takePeak() ?? 0)
    }

    /// 録音を止めてファイルを閉じる。一時停止中でもよい。書き込み中にエラーがあれば返す。
    @discardableResult
    func stop() async -> Error? {
        await pause()
        return await onQueue { () -> Error? in
            if !self.finished {
                self.finished = true
                for track in [self.system, self.mic] {
                    do {
                        try track?.wav.close()
                    } catch {
                        if self.writeError == nil { self.writeError = error }
                    }
                }
            }
            return self.writeError
        }
    }

    /// 区切りを閉じる。2トラックの長さを揃え、ヘッダーを今の長さにしてディスクへ書き出す
    /// （一時停止中に落ちても、ここまでの音がそのまま聞ける）
    @discardableResult
    private func sealSegment() -> TimeInterval {
        capturing = false
        let frames = max(system?.wav.frames ?? 0, mic?.wav.frames ?? 0)
        let seconds = Double(frames) / Double(Wav.recordingRate)
        guard !finished else { return seconds }
        for track in [system, mic] {
            do {
                try track?.padToLength(frames: frames)
                try track?.wav.flush()
            } catch {
                if writeError == nil { writeError = error }
            }
        }
        return seconds
    }

    private func onQueue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let track: TrackWriter?
        switch type {
        case .audio: track = system
        case .microphone: track = mic
        default: return
        }
        // 古い取り込み（止めた直後に遅れて届く分）の音は書かない
        guard stream === self.stream, capturing, !finished, let track, sampleBuffer.isValid,
              CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let now = CACurrentMediaTime()
        if origin == nil {
            origin = sampleBuffer.presentationTimeStamp
            wallStart = now
        }
        guard let origin else { return }
        do {
            try track.append(sampleBuffer, origin: origin, elapsed: now - wallStart, muted: type == .microphone && isMuted)
        } catch {
            if writeError == nil {
                writeError = error
                DispatchQueue.main.async { self.onWriteError?(error) }
            }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            // 自分で止めたもの（一時停止・停止の途中）と、止めた後の古い取り込みは無視する
            guard stream === self.stream else { return }
            self.stream = nil
            let recorded = self.sealSegment()
            DispatchQueue.main.async { self.onInterrupted?(error, recorded) }
        }
    }
}
