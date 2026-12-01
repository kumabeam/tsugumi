import AVFoundation
import CoreMedia

/// 録音の後半（受け取った音を 48kHz モノラルに直し、時間軸に並べて書く部分）を、
/// 合成した音で確かめる。実際の録音は画面収録の許可が要るので、許可なしで回せる検査として置いている。
enum SelfTest {
    static func run(folder: URL) throws -> Bool {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var passed = true

        func check(_ name: String, _ condition: Bool, _ detail: String) {
            print("\(condition ? "OK  " : "NG  ") \(name) … \(detail)")
            if !condition { passed = false }
        }

        // 1. Mac から出る音の形（48kHz・ステレオ・チャンネル別）
        do {
            let url = folder.appendingPathComponent("selftest-stereo.wav")
            let track = try TrackWriter(url: url)
            try feed(track, sampleRate: 48_000, channels: 2, interleaved: false, seconds: 3, activeChannels: [0, 1])
            try track.wav.close()
            let seconds = Double(Wav.monoFrames(url)) / Double(Wav.recordingRate)
            let peak = try Wav.peak(url)
            check("48kHz ステレオ", abs(seconds - 3) < 0.05 && abs(peak - 16_384) < 1_000, "長さ \(seconds)秒, 最大振幅 \(peak)")
        }

        // 2. 複数の機器を束ねたマイクの形（44.1kHz・3チャンネル・混在配置、声は1チャンネルだけ）
        do {
            let url = folder.appendingPathComponent("selftest-aggregate.wav")
            let track = try TrackWriter(url: url)
            try feed(track, sampleRate: 44_100, channels: 3, interleaved: true, seconds: 3, activeChannels: [0])
            try track.wav.close()
            let seconds = Double(Wav.monoFrames(url)) / Double(Wav.recordingRate)
            let peak = try Wav.peak(url)
            check("44.1kHz 3チャンネル", abs(seconds - 3) < 0.05 && abs(peak - 16_384 / 3) < 500, "長さ \(seconds)秒, 最大振幅 \(peak)")
        }

        // 3. 途中で1秒ぶん音が届かなかったとき、無音で埋めて時間軸を保つ
        do {
            let url = folder.appendingPathComponent("selftest-gap.wav")
            let track = try TrackWriter(url: url)
            try feed(track, sampleRate: 48_000, channels: 1, interleaved: false, seconds: 1, activeChannels: [0])
            try feed(track, sampleRate: 48_000, channels: 1, interleaved: false, seconds: 1, activeChannels: [0], startAt: 2)
            try track.wav.close()
            let seconds = Double(Wav.monoFrames(url)) / Double(Wav.recordingRate)
            check("音の欠落を無音で補う", abs(seconds - 3) < 0.05, "長さ \(seconds)秒（期待 3秒）")
        }

        // 4. 一時停止をはさんで再開したとき。止めていた間（ここでは 60 秒）は詰め、2トラックとも同じ位置から続ける。
        //    再開後の区切りの中で音が途切れたら、そこは無音で埋める
        do {
            let systemURL = folder.appendingPathComponent("selftest-pause-system.wav")
            let micURL = folder.appendingPathComponent("selftest-pause-mic.wav")
            let system = try TrackWriter(url: systemURL)
            let mic = try TrackWriter(url: micURL)
            try feed(system, sampleRate: 48_000, channels: 2, interleaved: false, seconds: 1, activeChannels: [0, 1])
            try feed(mic, sampleRate: 48_000, channels: 1, interleaved: false, seconds: 0.6, activeChannels: [0])
            // Recorder の一時停止と同じ手順: 長さを揃えてから、その位置で次の区切りを始める
            let paused = max(system.wav.frames, mic.wav.frames)
            for track in [system, mic] {
                try track.padToLength(frames: paused)
                try track.wav.flush()
                track.beginSegment(at: paused)
            }
            // ファイルの大きさではなく、ヘッダーに書かれた長さを読む（一時停止中に落ちても、そのまま聞ける長さ）
            let header = try Data(contentsOf: systemURL).subdata(in: 40..<44)
            let headerBytes = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            let headerSeconds = Double(headerBytes / 2) / Double(Wav.recordingRate)
            try feed(system, sampleRate: 48_000, channels: 2, interleaved: false, seconds: 0.5, activeChannels: [0, 1], originSeconds: 1_061)
            try feed(system, sampleRate: 48_000, channels: 2, interleaved: false, seconds: 0.5, activeChannels: [0, 1], startAt: 1, originSeconds: 1_061)
            try feed(mic, sampleRate: 48_000, channels: 1, interleaved: false, seconds: 1.5, activeChannels: [0], originSeconds: 1_061)
            try system.wav.close()
            try mic.wav.close()
            let systemSeconds = Double(Wav.monoFrames(systemURL)) / Double(Wav.recordingRate)
            let micSeconds = Double(Wav.monoFrames(micURL)) / Double(Wav.recordingRate)
            check("一時停止したらヘッダーを今の長さにする", abs(headerSeconds - 1) < 0.01, "長さ \(headerSeconds)秒（期待 1秒）")
            check(
                "一時停止をはさんで1本に続く",
                abs(systemSeconds - 2.5) < 0.05 && abs(micSeconds - 2.5) < 0.05,
                "相手 \(systemSeconds)秒・自分 \(micSeconds)秒（期待 どちらも 2.5秒）"
            )
            // 再開直後（1.0〜1.02 秒）に音があり、前の区切りとの間に無音の穴がない
            let resumedPeak = try peak(of: systemURL, from: 1.0, to: 1.02)
            check("再開した音が止めた位置から始まる", resumedPeak > 10_000, "1.00〜1.02秒の最大振幅 \(resumedPeak)")
        }

        for name in [
            "selftest-stereo.wav", "selftest-aggregate.wav", "selftest-gap.wav",
            "selftest-pause-system.wav", "selftest-pause-mic.wav",
        ] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        return passed
    }

    /// 名前を付けたときのフォルダ名の付け替え
    static func runRename(folder: URL) throws -> Bool {
        let base = folder.appendingPathComponent("rename")
        try? FileManager.default.removeItem(at: base)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let store = SessionStore(baseFolder: base)
        var passed = true
        func check(_ name: String, _ condition: Bool, _ detail: String) {
            print("\(condition ? "OK  " : "NG  ") \(name) … \(detail)")
            if !condition { passed = false }
        }
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        let stamp = SessionStore.folderName(startedAt: started, label: nil)

        var session = try store.create(source: .recording, startedAt: started)
        session.meta.title = "定例 / 11:00"
        try session.save()
        session = try store.renameFolder(of: session)
        check("名前をフォルダ名に付ける", session.folder.lastPathComponent == "\(stamp)_定例 - 11-00"
              && FileManager.default.fileExists(atPath: session.folder.appendingPathComponent(Session.metaFile).path),
              session.folder.lastPathComponent)

        // 同じ名前の別フォルダがあれば番号を足し、自分自身は数えない
        var other = try store.create(source: .recording, startedAt: started)
        other.meta.title = "定例 / 11:00"
        try other.save()
        other = try store.renameFolder(of: other)
        check("同名なら番号を足す", other.folder.lastPathComponent == "\(stamp)_定例 - 11-00-2", other.folder.lastPathComponent)
        let again = try store.renameFolder(of: session)
        check("同じ名前なら動かさない", again.folder == session.folder, again.folder.lastPathComponent)
        let againOther = try store.renameFolder(of: other)
        check("番号付きも動かさない", againOther.folder == other.folder, againOther.folder.lastPathComponent)

        // 取り込んだものは、名前がなければ元のファイル名のまま
        var imported = try store.create(source: .imported, startedAt: started, originalFile: URL(fileURLWithPath: "/tmp/会議.m4a"))
        imported = try store.renameFolder(of: imported)
        check("取り込みは元のファイル名を保つ", imported.folder.lastPathComponent == "\(stamp)_会議", imported.folder.lastPathComponent)
        imported.meta.title = "顧客"
        imported = try store.renameFolder(of: imported)
        imported.meta.title = nil
        imported = try store.renameFolder(of: imported)
        check("取り込みの名前を消すと元のファイル名に戻る", imported.folder.lastPathComponent == "\(stamp)_会議", imported.folder.lastPathComponent)

        // 大文字小文字だけの違いは動かさない（同じフォルダ扱いになる）
        session.meta.title = "ABC"
        session = try store.renameFolder(of: session)
        session.meta.title = "abc"
        let cased = try store.renameFolder(of: session)
        check("大文字小文字だけなら動かさない", cased.folder == session.folder, cased.folder.lastPathComponent)

        // 名前を消したら日時だけに戻る
        session.meta.title = nil
        session = try store.renameFolder(of: session)
        check("名前を消すと日時だけに戻る", session.folder.lastPathComponent == stamp, session.folder.lastPathComponent)
        return passed
    }

    /// 文字起こし待ちの間に録音が消され、同じ名前のフォルダで次の録音が始まったとき、
    /// 待ち行列に残った古い録音が、録音中のフォルダに手を出さないことを確かめる。
    @MainActor
    static func runQueueGuard(folder: URL) async throws -> Bool {
        let base = folder.appendingPathComponent("selftest-queue")
        try? FileManager.default.removeItem(at: base)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = SessionStore(baseFolder: base)

        // 消された古い録音（待ち行列に残っている側）
        var stale = try store.create(source: .recording, startedAt: Date().addingTimeInterval(-30))
        stale.meta.status = .recorded
        try FileManager.default.removeItem(at: stale.folder)

        // 同じ名前のフォルダで録音中の、新しい録音
        let live = Session(folder: stale.folder, meta: .init(startedAt: Date(), source: .recording, status: .recording))
        try FileManager.default.createDirectory(at: live.folder, withIntermediateDirectories: true)
        try live.save()
        let tracks = [Recorder.systemFile, Recorder.micFile].map { live.folder.appendingPathComponent($0) }
        for url in tracks {
            let track = try TrackWriter(url: url)
            try feed(track, sampleRate: 48_000, channels: 1, interleaved: false, seconds: 3, activeChannels: [0])
            try track.wav.close()
        }

        let pipeline = Pipeline()
        pipeline.enqueue(stale)
        repeat { try await Task.sleep(for: .milliseconds(200)) } while pipeline.isBusy

        let kept = tracks.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        let status = Session.load(folder: live.folder)?.meta.status
        let untouched = !FileManager.default.fileExists(atPath: live.transcriptURL.path)
        let passed = kept && status == .recording && untouched
        print("\(passed ? "OK  " : "NG  ") 録音中のフォルダを古い待ち行列から守る … 音声 \(kept ? "残っている" : "消えた"), 状態 \(status?.rawValue ?? "なし")")
        return passed
    }

    /// 文字起こしを途中でやめたとき、音声がそのまま残り「中止」の状態になることを確かめる。
    /// やっている最中の1件と、順番待ちの1件の両方。
    @MainActor
    static func runCancel(folder: URL) async throws -> Bool {
        let base = folder.appendingPathComponent("selftest-cancel")
        try? FileManager.default.removeItem(at: base)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = SessionStore(baseFolder: base)

        func makeRecording(startedAt: Date, seconds: Double) throws -> Session {
            var session = try store.create(source: .recording, startedAt: startedAt)
            let track = try TrackWriter(url: session.folder.appendingPathComponent(Recorder.micFile))
            try feed(track, sampleRate: 48_000, channels: 1, interleaved: false, seconds: seconds, activeChannels: [0])
            try track.wav.close()
            session.meta.status = .recorded
            try session.save()
            return session
        }
        let running = try makeRecording(startedAt: Date().addingTimeInterval(-120), seconds: 60)
        let queued = try makeRecording(startedAt: Date(), seconds: 3)

        guard WhisperTools.isReady else {
            print("NG   文字起こしの中止 … モデルが無いので確かめられません")
            return false
        }
        let pipeline = Pipeline()
        pipeline.enqueue(running)
        pipeline.enqueue(queued)
        // 順番待ちの方を先に外す
        pipeline.cancel(folder: queued.folder)
        // whisper が実際に動き出してから止める（準備中の中止は別の経路）
        var waited = 0
        while !pipeline.isTranscribing, waited < 150 { try await Task.sleep(for: .milliseconds(100)); waited += 1 }
        let started = pipeline.isTranscribing
        pipeline.cancel(folder: running.folder)
        waited = 0
        while pipeline.isBusy, waited < 300 { try await Task.sleep(for: .milliseconds(100)); waited += 1 }

        func check(_ session: Session) -> (ok: Bool, detail: String) {
            let status = Session.load(folder: session.folder)?.meta.status
            let kept = FileManager.default.fileExists(atPath: session.folder.appendingPathComponent(Recorder.micFile).path)
            let untouched = !FileManager.default.fileExists(atPath: session.transcriptURL.path)
            return (status == .cancelled && kept && untouched, "状態 \(status?.rawValue ?? "なし"), 音声 \(kept ? "残っている" : "消えた")")
        }
        let first = check(running)
        let second = check(queued)
        let passed = started && first.ok && second.ok && !pipeline.isBusy
        print("\(passed ? "OK  " : "NG  ") 文字起こしの中止 … 実行中: \(first.detail)\(started ? "" : "（whisper が始まる前に終わった）") / 順番待ち: \(second.detail)")
        return passed
    }

    /// モノラル WAV の、指定した区間の最大振幅
    private static func peak(of url: URL, from start: Double, to end: Double) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let first = Int(start * Double(Wav.recordingRate))
        let count = Int((end - start) * Double(Wav.recordingRate))
        try handle.seek(toOffset: UInt64(Wav.headerSize + first * 2))
        let data = try handle.read(upToCount: count * 2) ?? Data()
        return data.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
    }

    /// 440Hz・振幅 0.5 の音を、実際の録音と同じ細切れのバッファで流し込む。
    private static func feed(
        _ track: TrackWriter, sampleRate: Double, channels: Int, interleaved: Bool,
        seconds: Double, activeChannels: Set<Int>, startAt: Double = 0, originSeconds: Int64 = 1_000
    ) throws {
        let framesPerBuffer = 1024
        let total = Int(seconds * sampleRate)
        let origin = CMTime(value: originSeconds, timescale: 1)
        var position = 0
        while position < total {
            let count = min(framesPerBuffer, total - position)
            let time = startAt + Double(position) / sampleRate
            let sampleBuffer = try makeSampleBuffer(
                sampleRate: sampleRate, channels: channels, interleaved: interleaved,
                frames: count, firstFrame: Int(startAt * sampleRate) + position, activeChannels: activeChannels,
                time: origin + CMTime(seconds: time, preferredTimescale: 1_000_000)
            )
            try track.append(sampleBuffer, origin: origin, elapsed: time)
            position += count
        }
    }

    private static func makeSampleBuffer(
        sampleRate: Double, channels: Int, interleaved: Bool, frames: Int, firstFrame: Int,
        activeChannels: Set<Int>, time: CMTime
    ) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: UInt32(4 * (interleaved ? channels : 1)),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * (interleaved ? channels : 1)),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard let format = AVAudioFormat(streamDescription: &description)
                ?? AVAudioFormat(streamDescription: &description, channelLayout: AVAudioChannelLayout(
                    layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let data = buffer.floatChannelData else {
            throw TsugumiError.message("検査用の音声を作れません")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        let stride = buffer.stride
        for channel in 0..<channels {
            for frame in 0..<frames {
                let phase = 2 * Double.pi * 440 * Double(firstFrame + frame) / sampleRate
                data[channel][frame * stride] = activeChannels.contains(channel) ? Float(0.5 * sin(phase)) : 0
            }
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: time,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        var status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw TsugumiError.message("検査用の音声を作れません（\(status)）")
        }
        status = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: buffer.audioBufferList
        )
        guard status == noErr else {
            throw TsugumiError.message("検査用の音声を作れません（\(status)）")
        }
        return sampleBuffer
    }
}
