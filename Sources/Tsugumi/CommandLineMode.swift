import Foundation

/// メニューバーを出さずに、取り込みや録音を1回だけ実行する。動作確認用。
///
///     Tsugumi transcribe <音声ファイル> <出力フォルダ>
///     Tsugumi record <秒数> <出力フォルダ> [<一時停止する秒>:<止めておく秒>] … 秒数は止めていた間を含まない
///     Tsugumi resume <出力フォルダ>   … 途中で終わった録音を拾って文字起こしする
///     Tsugumi selftest <出力フォルダ> … 合成した音で、変換と時間合わせを確かめる
///     Tsugumi fetch-model <保存フォルダ> … モデルのダウンロードを試す（約3GB）
@MainActor
enum CommandLineMode {
    static let commands: Set<String> = ["transcribe", "record", "resume", "selftest", "fetch-model"]

    static func run(_ arguments: [String]) -> Never {
        Task { @MainActor in
            do {
                if arguments[0] == "selftest", arguments.count == 2 {
                    let folder = URL(fileURLWithPath: arguments[1])
                    let audio = try SelfTest.run(folder: folder)
                    let queue = try await SelfTest.runQueueGuard(folder: folder)
                    let cancel = try await SelfTest.runCancel(folder: folder)
                    let rename = try SelfTest.runRename(folder: folder)
                    exit(audio && queue && cancel && rename ? 0 : 1)
                }
                if arguments[0] == "fetch-model", arguments.count == 2 {
                    exit(await fetchModel(into: URL(fileURLWithPath: arguments[1])) ? 0 : 1)
                }
                let counts: Set<Int> = arguments[0] == "resume" ? [2] : arguments[0] == "record" ? [3, 4] : [3]
                guard counts.contains(arguments.count) else {
                    throw TsugumiError.message("使い方: Tsugumi transcribe <ファイル> <出力フォルダ> / record <秒数> <出力フォルダ> [<一時停止する秒>:<止めておく秒>] / resume <出力フォルダ>")
                }
                let folder = arguments[arguments[0] == "resume" ? 1 : 2]
                let store = SessionStore(baseFolder: URL(fileURLWithPath: folder))
                let sessions = try await sessions(for: arguments, store: store)
                for session in sessions {
                    let finished = try await transcribe(session)
                    print(finished.transcriptURL.path)
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("エラー: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }

    private static func sessions(for arguments: [String], store: SessionStore) async throws -> [Session] {
        switch arguments[0] {
        case "transcribe":
            let source = URL(fileURLWithPath: arguments[1])
            return [try store.create(source: .imported, startedAt: Date(), originalFile: source)]
        case "record":
            let pause = arguments.count > 3 ? arguments[3].split(separator: ":").compactMap { Double($0) } : []
            return [try await record(
                seconds: Double(arguments[1]) ?? 5, pause: pause.count == 2 ? (pause[0], pause[1]) : nil, store: store
            )]
        default:
            return try store.sessions(with: [.recording, .recorded]).map { found in
                var session = found
                session.meta.status = .recorded
                try session.save()
                return session
            }
        }
    }

    private static func record(seconds: Double, pause: (at: Double, length: Double)?, store: SessionStore) async throws -> Session {
        var session = try store.create(source: .recording, startedAt: Date())
        let recorder = Recorder()
        do {
            try await recorder.start(folder: session.folder)
        } catch {
            try? FileManager.default.removeItem(at: session.folder)
            throw error
        }
        if let pause, pause.at < seconds {
            try await Task.sleep(for: .seconds(pause.at))
            let recorded = await recorder.pause()
            print("一時停止（\(recorded)秒まで録音済み）")
            try await Task.sleep(for: .seconds(pause.length))
            try await recorder.resume()
            print("再開")
            try await Task.sleep(for: .seconds(seconds - pause.at))
        } else {
            try await Task.sleep(for: .seconds(seconds))
        }
        if let error = await recorder.stop() { throw error }
        session.meta.status = .recorded
        try session.save()
        return session
    }

    /// 初回起動と同じダウンロードを、指定フォルダに対して行う。
    private static func fetchModel(into folder: URL) async -> Bool {
        let store = ModelStore(folder: folder)
        var lastPrinted = -1
        return await withCheckedContinuation { continuation in
            store.onChange = {
                switch store.state {
                case .downloading(let received, let total):
                    let percent = total > 0 ? Int(Double(received) / Double(total) * 100) : 0
                    if percent / 5 != lastPrinted / 5 {
                        lastPrinted = percent
                        print("\(percent)%  \(received) / \(total)")
                    }
                case .ready(let url):
                    print("完了: \(url.path)")
                    continuation.resume(returning: true)
                case .failed(let reason):
                    print("失敗: \(reason)")
                    continuation.resume(returning: false)
                }
            }
            // 保存先に置いてあるものではなく、必ずダウンロードを試す
            store.forceDownloadForTesting()
        }
    }

    private static func transcribe(_ session: Session) async throws -> Session {
        let pipeline = Pipeline()
        return try await withCheckedThrowingContinuation { continuation in
            pipeline.onFinished = { finished, error in
                _ = pipeline // 終わるまで保持する
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: finished)
                }
            }
            pipeline.enqueue(session)
        }
    }
}
