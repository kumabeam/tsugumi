import AVFoundation
import Foundation

/// 録音や取り込みファイルを、順番に文字起こししていく。
@MainActor
final class Pipeline {
    /// 待ち件数や進み具合が変わったとき（メニューの表示更新用）
    var onChange: (() -> Void)?
    /// 1件終わったとき。失敗なら error が入る
    var onFinished: ((Session, Error?) -> Void)?
    /// 聞き返し用の音声ができた（文字起こしとは別に作ったとき）
    var onPrepared: ((Session) -> Void)?

    private(set) var waiting: [Session] = []
    private(set) var current: Session?
    private(set) var progress = 0
    private var running = false
    private var cancelled = false
    /// いまの1件だけをやめる指示が出ているか
    private var skipping = false
    /// フォルダごとの、先に作っている聞き返し用の音声。文字起こしはこれが終わるのを待つ
    private var listeningTasks: [String: Task<Void, Never>] = [:]
    /// The latest copy being made for an import. They run one at a time, so a launch with many old imports stays light
    private var importCopies: Task<Void, Never>?
    private let transcriber = Transcriber()

    /// これより小さい最大振幅しかないトラックは「音が入っていない」とみなす
    private nonisolated static let silencePeak = 50

    var isBusy: Bool { current != nil || !waiting.isEmpty }

    /// この録音が、処理中か順番待ちか
    func isQueued(folder: URL) -> Bool {
        current?.folder.path == folder.path || waiting.contains { $0.folder.path == folder.path }
    }
    var pendingCount: Int { waiting.count + (current == nil ? 0 : 1) }

    func enqueue(_ session: Session) {
        waiting.append(session)
        onChange?()
        kick()
    }

    /// 止まっていた処理を動かす（モデルのダウンロードが終わったときなど）。
    func kick() {
        if !running, !waiting.isEmpty { Task { await drain() } }
    }

    /// whisper が動いているか（動作確認用）
    var isTranscribing: Bool { transcriber.isRunning }

    /// 文字起こしの準備（モデル）ができておらず、待っている状態か
    var isWaitingForModel: Bool { !waiting.isEmpty && !running && !WhisperTools.isReady }

    /// 一覧から消された録音を、待ち行列からも外す。
    func discard(folder: URL) {
        waiting.removeAll { $0.folder.path == folder.path }
        onChange?()
    }

    /// 待ち行列に入れたときの録音が、いまもそのフォルダにあるか。
    /// 待っている間に消され、同じ名前のフォルダで別の録音が始まっていることがある。
    /// そのフォルダに手を出すと、録音中の音声を消してしまう。
    private nonisolated static func isSameRecording(_ session: Session, allowing statuses: Set<Session.Status>) -> Bool {
        guard let onDisk = Session.load(folder: session.folder) else { return false }
        // 保存した日時は秒までなので、1秒未満の差は同じとみなす
        return abs(onDisk.meta.startedAt.timeIntervalSince(session.meta.startedAt)) < 1
            && statuses.contains(onDisk.meta.status)
    }

    /// 1件の文字起こしをやめる。録音の音声はそのまま残り、「やり直す」でまた始められる。
    func cancel(folder: URL) {
        if current?.folder.path == folder.path {
            skipping = true
            transcriber.cancel()
            return
        }
        guard let index = waiting.firstIndex(where: { $0.folder.path == folder.path }) else { return }
        var session = waiting.remove(at: index)
        onChange?()
        guard Self.isSameRecording(session, allowing: [.recorded]) else { return }
        // 順番待ちの間に付けられた名前を、古い内容で上書きしない
        if let onDisk = Session.load(folder: session.folder) { session.meta.title = onDisk.meta.title }
        session.meta.status = .cancelled
        session.meta.error = nil
        try? session.save()
        onFinished?(session, nil)
    }

    /// アプリ終了時に呼ぶ。途中の分は「文字起こし待ち」のまま残り、次回起動時に再開される
    /// （どれを再開するかはアプリ側が覚えている）。
    func cancelAll() {
        cancelled = true
        waiting.removeAll()
        transcriber.cancel()
    }

    private func drain() async {
        running = true
        while !waiting.isEmpty {
            // モデルがまだ無ければ、ここで止まる。揃ったら kick() で再開する
            guard WhisperTools.isReady else { break }
            var session = waiting.removeFirst()
            guard Self.isSameRecording(session, allowing: [.recorded]) else {
                onChange?()
                continue
            }
            current = session
            progress = 0
            skipping = false
            transcriber.reset()
            onChange?()

            var failure: Error?
            do {
                try await process(&session)
                session.meta.status = .done
                session.meta.error = nil
            } catch {
                // 「中止」はアプリ終了より先に見る。終了で break すると保存されず、次回起動で再開してしまう
                if skipping {
                    session.meta.status = .cancelled
                    session.meta.error = nil
                    Self.removeIntermediateFiles(in: session.folder)
                } else if cancelled {
                    break
                } else {
                    failure = error
                    session.meta.status = .failed
                    session.meta.error = error.localizedDescription
                }
            }
            // 文字起こしの間に付けられた名前を、古い内容で上書きしない
            if let onDisk = Session.load(folder: session.folder) { session.meta.title = onDisk.meta.title }
            try? session.save()
            current = nil
            onChange?()
            onFinished?(session, failure)
        }
        running = false
    }

    private func process(_ session: inout Session) async throws {
        let tools = try WhisperTools.locate()
        let folder = session.folder
        let source = session.meta.source
        let original = session.meta.originalFile
        let microphone = source == .recording ? session.meta.microphone : nil

        // 先に聞き返し用の音声を作っている最中なら、終わるのを待つ（同じファイルを同時に触らない）
        if let making = listeningTasks[folder.path] { await making.value }

        // 音声ファイルの準備は重いのでメインスレッドの外で行う
        let prepared = try await Task.detached(priority: .userInitiated) { () -> Prepared in
            switch source {
            case .recording: return try Self.prepareRecording(in: folder)
            case .imported: return try await Self.prepareImport(original: original, in: folder)
            }
        }.value

        let duration = prepared.duration
        guard duration >= 1 else {
            throw TsugumiError.message("録音が短すぎます（1秒未満）")
        }
        session.meta.durationSeconds = duration

        // 聞き返し用の音声は文字起こしの前に作る（文字起こしの間も再生できるように）
        if skipping { throw CancellationError() }
        let forListening = session
        await Task.detached(priority: .utility) {
            switch source {
            case .recording: Self.makeListeningCopy(tracks: prepared.tracks, session: forListening)
            case .imported: await Self.makeImportListeningCopy(session: forListening, fallback: prepared.wav)
            }
        }.value
        onChange?()

        // 音声の準備中に「中止」が押されていたら、whisper を始めない
        if skipping { throw CancellationError() }
        let segments = try await transcriber.run(wav: prepared.wav, diarize: prepared.diarize, tools: tools, audioSeconds: duration) { percent in
            Task { @MainActor [weak self] in
                self?.progress = percent
                self?.onChange?()
            }
        }

        let lines = TranscriptFormatter.lines(from: segments, labelled: prepared.diarize)
        let text = TranscriptFormatter.markdown(
            lines: lines,
            startedAt: session.meta.startedAt,
            duration: duration,
            sourceNote: prepared.sourceNote + (microphone.map { "／使用マイク: \($0)" } ?? ""),
            modelName: tools.model.deletingPathExtension().lastPathComponent
        )
        try text.write(to: session.transcriptURL, atomically: true, encoding: .utf8)

        let finished = session
        await Task.detached(priority: .utility) {
            Self.archive(prepared, session: finished)
        }.value
    }

    /// 中止したとき、whisper に渡すために作った音声だけ消す（録音そのものは残す）
    private nonisolated static func removeIntermediateFiles(in folder: URL) {
        for name in [whisperInput, "stereo.wav", "mix.wav", "import.wav"] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: - 音声の準備

    private struct Prepared: Sendable {
        /// whisper に渡す 16kHz の音声
        var wav: URL
        var diarize: Bool
        var duration: Double
        var sourceNote: String
        /// 録音したトラックのうち、音が入っていたもの（聞き返し用の音声の材料）
        var tracks: [URL] = []
    }

    private nonisolated static let whisperInput = "whisper-input.wav"

    /// 聞き返し用の音声を作っている最中（フォルダの中のファイルを触っている）
    func isPreparing(folder: URL) -> Bool { listeningTasks[folder.path] != nil }
    var preparingFolders: Set<String> { Set(listeningTasks.keys) }

    /// 文字起こしを待たずに、聞き返し用の音声（audio.m4a）だけ先に作る。
    /// 録音が終わった直後に呼ぶ。文字起こしを後回しにしていても再生できるようにするため
    func makeListeningCopy(for session: Session) {
        let key = session.folder.path
        guard listeningTasks[key] == nil else { return }
        let source = session.meta.source
        let previous = source == .imported ? importCopies : nil
        let task = Task.detached(priority: .utility) {
            switch source {
            case .recording:
                if let tracks = try? Self.activeTracks(in: session.folder), !tracks.isEmpty {
                    Self.makeListeningCopy(tracks: tracks, session: session)
                }
            case .imported:
                await previous?.value
                await Self.makeImportListeningCopy(session: session, fallback: nil)
            }
            await MainActor.run { [weak self] in
                self?.listeningTasks[key] = nil
                self?.onChange?()
                self?.onPrepared?(session)
            }
        }
        listeningTasks[key] = task
        if source == .imported { importCopies = task }
        // The folder is in use from now on; let the list know before the copy is done
        onChange?()
    }

    /// 録音したトラックのうち、音が入っていたもの
    private nonisolated static func activeTracks(in folder: URL) throws -> [URL] {
        let files = FileManager.default
        func isActive(_ url: URL) throws -> Bool {
            guard files.fileExists(atPath: url.path) else { return false }
            try Wav.repairMonoHeader(url)
            return try Wav.peak(url) >= silencePeak
        }
        return try [Recorder.systemFile, Recorder.micFile]
            .map { folder.appendingPathComponent($0) }
            .filter { try isActive($0) }
    }

    private nonisolated static func prepareRecording(in folder: URL) throws -> Prepared {
        let files = FileManager.default
        let system = folder.appendingPathComponent(Recorder.systemFile)
        let mic = folder.appendingPathComponent(Recorder.micFile)
        let whisper = folder.appendingPathComponent(whisperInput)

        func seconds(_ url: URL) -> Double {
            Double(Wav.monoFrames(url)) / Double(Wav.recordingRate)
        }
        let active = try activeTracks(in: folder)
        let systemActive = active.contains(system)
        let micActive = active.contains(mic)

        switch (systemActive, micActive) {
        case (true, true):
            // 左 = Mac から出た音（相手）、右 = マイク（自分）のステレオにして、話者を区別させる
            let stereo = folder.appendingPathComponent("stereo.wav")
            try Wav.interleave(left: system, right: mic, to: stereo)
            try Wav.downsampleForWhisper(stereo, to: whisper)
            try? files.removeItem(at: stereo)
            return Prepared(
                wav: whisper, diarize: true, duration: max(seconds(system), seconds(mic)),
                sourceNote: "Mac で録音（相手 = Mac から出た音／自分 = マイク）", tracks: [system, mic]
            )
        case (false, true):
            try Wav.downsampleForWhisper(mic, to: whisper)
            return Prepared(
                wav: whisper, diarize: false, duration: seconds(mic),
                sourceNote: "Mac で録音（マイクのみ）", tracks: [mic]
            )
        case (true, false):
            try Wav.downsampleForWhisper(system, to: whisper)
            return Prepared(
                wav: whisper, diarize: false, duration: seconds(system),
                sourceNote: "Mac で録音（Mac から出た音のみ。マイクは無音）", tracks: [system]
            )
        case (false, false):
            throw TsugumiError.message("音が録れていませんでした")
        }
    }

    private nonisolated static func prepareImport(original: String?, in folder: URL) async throws -> Prepared {
        guard let original else { throw TsugumiError.message("取り込み元のファイルがわかりません") }
        var source = URL(fileURLWithPath: original)
        let name = source.lastPathComponent
        if !FileManager.default.fileExists(atPath: source.path) {
            // The original was moved or deleted: transcribe again from the copy kept in the folder
            source = folder.appendingPathComponent(Session.audioFile)
            guard Wav.fileSize(source) > 0 else {
                throw TsugumiError.message("取り込み元のファイルが見つかりません: \(name)")
            }
        }
        let wav = folder.appendingPathComponent("import.wav")
        try? FileManager.default.removeItem(at: wav)
        try await AudioImporter.convert(source, to: wav)
        return Prepared(
            wav: wav, diarize: false, duration: Double(Wav.monoFrames(wav)) / Double(Wav.whisperRate),
            sourceNote: "ファイル取り込み（\(name)）"
        )
    }

    /// Keeps a listening copy (audio.m4a) of an imported file, so playback survives the original being moved or deleted.
    /// - Parameter fallback: the 16 kHz audio made for whisper, used when the original cannot be converted any other way
    private nonisolated static func makeImportListeningCopy(session: Session, fallback: URL?) async {
        let folder = session.folder
        let statuses: Set<Session.Status> = [.recorded, .done, .failed, .cancelled]
        guard isSameRecording(session, allowing: statuses), let path = session.meta.originalFile else { return }
        let files = FileManager.default
        let audio = folder.appendingPathComponent(Session.audioFile)
        let original = URL(fileURLWithPath: path)
        guard Wav.fileSize(audio) == 0, files.fileExists(atPath: original.path) else { return }

        // A new name for every attempt: a file left over from a failed converter must not block the next one
        var attempts: [URL] = []
        defer { attempts.forEach { try? files.removeItem(at: $0) } }
        func attempt() -> URL {
            let url = folder.appendingPathComponent("audio-\(UUID().uuidString).tmp.m4a")
            attempts.append(url)
            return url
        }
        func run(_ tool: String, _ arguments: [String]) -> Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return false
            }
            return process.terminationStatus == 0
        }
        func encode(_ source: URL, to output: URL) -> Bool {
            run("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", "-b", "80000", source.path, output.path])
        }
        func export(to output: URL) async -> Bool {
            let asset = AVURLAsset(url: original)
            guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return false }
            return (try? await session.export(to: output, as: .m4a)) != nil
        }
        func ffmpeg(to output: URL) -> Bool {
            guard let tool = AudioImporter.ffmpegURL() else { return false }
            return run(tool.path, ["-y", "-loglevel", "error", "-i", original.path, "-vn", "-c:a", "aac", "-b:a", "96k", output.path])
        }

        // Plain audio first, then video containers, then formats macOS cannot read, then the low-rate audio
        var made: URL?
        var output = attempt()
        if encode(original, to: output), Wav.fileSize(output) > 0 { made = output }
        if made == nil {
            output = attempt()
            if await export(to: output), Wav.fileSize(output) > 0 { made = output }
        }
        if made == nil {
            output = attempt()
            if ffmpeg(to: output), Wav.fileSize(output) > 0 { made = output }
        }
        if made == nil, let fallback {
            output = attempt()
            if encode(fallback, to: output), Wav.fileSize(output) > 0 { made = output }
        }
        // The folder may have been deleted or reused while converting
        guard let made, isSameRecording(session, allowing: statuses), Wav.fileSize(audio) == 0 else { return }
        try? files.moveItem(at: made, to: audio)
    }

    /// 録音を聞き返し用の m4a（audio.m4a）にする。
    /// - Parameter tracks: 音が入っていたトラック（1本か2本）
    private nonisolated static func makeListeningCopy(tracks: [URL], session: Session) {
        guard session.meta.source == .recording else { return }
        let folder = session.folder
        guard isSameRecording(session, allowing: [.recorded]) else { return }
        let files = FileManager.default
        let audio = folder.appendingPathComponent(Session.audioFile)

        // やり直しのとき、録音より新しい m4a が既にあれば作り直さない（再生中のファイルを消さない）
        func modified(_ url: URL) -> Date {
            (try? files.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        }
        if Wav.fileSize(audio) > 0, tracks.allSatisfy({ modified(audio) >= modified($0) }) { return }

        // 相手と自分を混ぜて、両耳から普通に聞こえる1本にする。
        // 作業ファイルは呼び出しごとに別の名前にして、同時に走っても互いを壊さない
        guard var listening = tracks.first else { return }
        let stamp = UUID().uuidString
        let mix = folder.appendingPathComponent("mix-\(stamp).wav")
        defer { try? files.removeItem(at: mix) }
        if tracks.count == 2 {
            do {
                try Wav.mix(tracks[0], tracks[1], to: mix)
                listening = mix
            } catch {
                return
            }
        }

        let temporary = folder.appendingPathComponent("audio-\(stamp).tmp.m4a")
        defer { try? files.removeItem(at: temporary) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", "m4af", "-d", "aac", "-b", "80000", listening.path, temporary.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return
        }
        // 途中のファイルを再生させないよう、できあがってから本来の名前にする
        guard process.terminationStatus == 0, Wav.fileSize(temporary) > 0 else { return }
        try? FileManager.default.removeItem(at: audio)
        try? FileManager.default.moveItem(at: temporary, to: audio)
    }

    /// 文字起こしが済んだら作業用の WAV を消す。聞き返し用の m4a ができていなければ残す（音声を失わない）。
    private nonisolated static func archive(_ prepared: Prepared, session: Session) {
        let folder = session.folder
        // 作業用の WAV を消す処理なので、別の録音のフォルダになっていたら何もしない
        guard isSameRecording(session, allowing: [.recorded]) else { return }
        if session.meta.source == .recording {
            guard Wav.fileSize(folder.appendingPathComponent(Session.audioFile)) > 0 else { return }
        }
        let workFiles = [Recorder.systemFile, Recorder.micFile, "stereo.wav", "mix.wav", "import.wav", whisperInput]
        for name in workFiles { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    }
}
