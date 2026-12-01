import Foundation

/// 録音の経過時間。一時停止していた間は数えない
struct RecordingClock: Equatable {
    /// 一時停止していた分だけ後ろへずらした開始時刻。今との差が録れている長さになる
    private(set) var since: Date
    private(set) var pausedAt: Date?

    init(since: Date) {
        self.since = since
    }

    var isPaused: Bool { pausedAt != nil }

    func elapsed(at now: Date = Date()) -> TimeInterval {
        max(0, (pausedAt ?? now).timeIntervalSince(since))
    }

    /// - Parameter recorded: ファイルに書けている長さ。止まってから気づいたとき（スリープ明けなど）も、表示をファイルに合わせる
    mutating func pause(at now: Date = Date(), recorded: TimeInterval) {
        pausedAt = now
        since = now.addingTimeInterval(-recorded)
    }

    mutating func resume(at now: Date = Date()) {
        guard let pausedAt else { return }
        since = since.addingTimeInterval(now.timeIntervalSince(pausedAt))
        self.pausedAt = nil
    }
}
