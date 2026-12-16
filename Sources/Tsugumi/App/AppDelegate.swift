import AppKit
import os
import AVFoundation
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private enum State {
        case idle
        case starting
        /// 一時停止中もこの状態（clock.isPaused）。ファイルは開いたまま
        case recording(Session, clock: RecordingClock)
        case stopping
    }

    private static let detectKey = "detectMeetings"
    /// 録音が終わったら自動で文字起こしを始めるか。初期値はオフ（自分の都合のいいときに始める）
    private static let autoTranscribeKey = "autoTranscribe"
    private var autoTranscribe: Bool { UserDefaults.standard.bool(forKey: Self.autoTranscribeKey) }
    /// 終了時に処理中・順番待ちだった録音。次回起動時にそこだけ再開する
    private static let queuedKey = "queuedFolders"
    private var savedQueue: Set<String> = []
    /// Folders of files imported while recording. Their transcription starts once the recording has ended
    private var heldImports: [String] = []

    private let store = SessionStore()
    private let pipeline = Pipeline()
    private let sleepGuard = SleepGuard()
    private let notifier = Notifier()
    private let models = ModelStore()
    private let updater = Updater()
    private let micMonitor = MicActivityMonitor()
    private lazy var library = LibraryModel(store: store)
    private var libraryWindow: NSWindow?
    private lazy var settings = SettingsModel(baseFolder: store.baseFolder)
    private var settingsWindow: NSWindow?

    private var statusItem: NSStatusItem!
    private var recorder: Recorder?
    private var state: State = .idle
    private var timer: Timer?
    /// 録音していないときの音量表示。録音一覧ウィンドウを開いている間だけ動く
    private var monitor: LevelMonitor?
    /// メーターの読み取り。録音中も録音前も、0.1 秒おき（1 秒だと遅れて見える）
    private var levelTimer: Timer?
    private static let levelInterval: TimeInterval = 0.1
    /// 始めている途中の監視。止めるときはこれを待ってから止める（録音と取り込みが重ならないように）
    private var monitorStartTask: Task<Void, Never>?
    /// 止めている途中の監視。続けて止める・始めるときはこれを待つ
    private var monitorStopTask: Task<Void, Never>?
    /// マイクを替えて測り直している途中（メーターを消さないため）
    private var monitorRestarting = false
    /// 止めるたびに増やす。始めている途中で要らなくなったのを見分ける
    private var monitorGeneration = 0
    /// 勝手に止まった・始められなかった回数。続くときは諦める（ウィンドウを開き直せばまた試す）
    private var monitorFailures = 0
    private static let monitorFailureLimit = 5
    private static let levelsLog = Logger(subsystem: "io.github.kumabeam.tsugumi", category: "levels")
    /// 録音中、最後に音（相手か自分）が届いた時刻。無音が続いたときの通知に使う
    private var lastSoundAt = Date()
    private var warnedSilence = false
    private static let silenceWarningAfter: TimeInterval = 5 * 60
    private var hotKey: HotKey?
    private var libraryKeyMonitor: Any?
    private static let screenCaptureAskedKey = "screenCaptureAsked"
    private var lastMeetingNotice = Date.distantPast
    /// 一時停止と再開の切り替え。前の切り替えが終わってから次を行う（停止もこれを待つ）
    private var switchTask: Task<Void, Never>?
    /// 画面のロック・スリープ・ユーザーの切り替えで一時停止した。戻ってきたら知らせる
    private var pausedBySystem = false
    /// 再開を始めて、まだ録音中の表示に戻していない
    private var resumeInFlight = false
    /// 取り込みが勝手に止まった回数。再開の確認と止まった合図の前後関係を見る
    private var interruptions = 0
    /// 停止の処理。終了がこれを待つ
    private var stopTask: Task<Void, Never>?

    // MARK: - 起動と終了

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: [
            Self.detectKey: true, Self.autoTranscribeKey: false, Appearance.key: Appearance.system.rawValue,
        ])
        Appearance.apply()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        if let button = statusItem.button {
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            button.imagePosition = .imageLeading
            // メニューバーのアイコンにファイルを落とせるようにする
            let dropView = DropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onDrop = { [weak self] urls in self?.importFiles(urls) }
            button.addSubview(dropView)
        }

        pipeline.onChange = { [weak self] in self?.render() }
        pipeline.onFinished = { [weak self] session, error in self?.transcriptionFinished(session, error: error) }
        pipeline.onPrepared = { [weak self] session in self?.syncFolderName(session) }
        notifier.onStartRequested = { [weak self] in self?.startRecording() }
        notifier.onResumeRequested = { [weak self] in self?.resumeRecording() }
        notifier.onOpenSession = { [weak self] folder in self?.showLibrary(selecting: folder) }
        library.actions = .init(
            toggleRecording: { [weak self] in self?.toggleRecording() },
            retry: { [weak self] session in self?.retry(session) },
            importFiles: { [weak self] urls in self?.importFiles(urls) },
            willDelete: { [weak self] session in
                self?.heldImports.removeAll { $0 == session.folder.path }
                self?.pipeline.discard(folder: session.folder)
            },
            cancelTranscription: { [weak self] session in self?.pipeline.cancel(folder: session.folder) },
            chooseFiles: { [weak self] in self?.chooseFiles() },
            selectMicrophone: { [weak self] id in
                Microphones.select(id: id)
                // 設定ウィンドウを開いていれば、そちらの表示も合わせる
                self?.settings.refresh()
                self?.restartMonitor()
            },
            transcribe: { [weak self] session in self?.retry(session) },
            toggleMute: { [weak self] in self?.toggleMute() },
            togglePause: { [weak self] in self?.togglePause() }
        )
        installLibraryKeys()
        settings.changeBaseFolder = { [weak self] in self?.changeBaseFolder() }
        settings.microphoneChanged = { [weak self] in self?.restartMonitor() }
        settings.checkForUpdates = { [weak self] in self?.updater.check() }
        NSApp.mainMenu = Self.makeMainMenu()
        // Dock と ⌘Tab に出るアイコンを明示する。起動後に「普通のアプリ」へ切り替える作りだと、
        // macOS が古い（アイコン無しの頃の）絵を使い続けることがあるため
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
        notifier.setUp()

        // ⌃⌥⌘R で録音の開始／停止
        hotKey = HotKey(keyCode: kVK_ANSI_R, modifiers: controlKey | optionKey | cmdKey) { [weak self] in
            self?.toggleRecording()
        }
        micMonitor.onChange = { [weak self] started in self?.micActivityChanged(started) }
        micMonitor.start()
        observeSystemPause()

        models.onChange = { [weak self] in self?.modelStateChanged() }
        models.onReady = { [weak self] in self?.pipeline.kick() }
        library.actions.retryModelDownload = { [weak self] in self?.models.retry() }

        render()
        resumeUnfinished()
        showLibrary()
        models.ensure()
    }

    private func modelStateChanged() {
        library.setModelStatus(models.progressText, failed: { if case .failed = models.state { return true }; return false }())
        render()
    }

    /// 起動済みのアプリをもう一度開いたとき（Finder でダブルクリックなど）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showLibrary()
        return false
    }

    // MARK: - 録音一覧ウィンドウ

    private func showLibrary(selecting folder: URL? = nil) {
        library.reload()
        // 通知からの呼び出しは、その後に名前が変わって別のフォルダ名になっていることがある
        if let folder, library.items.contains(where: { $0.id == folder.path }) { library.selection = folder.path }

        if libraryWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.title = "Tsugumi"
            window.contentViewController = NSHostingController(rootView: LibraryView(model: library))
            window.setContentSize(NSSize(width: 980, height: 640))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("Library")
            libraryWindow = window
        }
        // ウィンドウを出している間だけ、Dock とメニューを持つ普通のアプリとして振る舞う
        NSApp.setActivationPolicy(.regular)
        libraryWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        monitorFailures = 0
        startMonitorIfNeeded()
    }

    @objc private func openLibrary() {
        showLibrary()
    }

    /// 録音一覧ウィンドウのキー操作。スペースで再生／一時停止、⌘⌫ で選んでいる録音をゴミ箱へ。
    /// 文字を打っている最中（タイトル、検索）はどちらも文字入力に任せる。
    /// SwiftUI の keyboardShortcut だと入力欄のキーまで奪ってしまうので、ここで見る
    private func installLibraryKeys() {
        libraryKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard !event.isARepeat, let window = event.window else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, window === self.libraryWindow else { return false }
                let responder = window.firstResponder
                if responder is NSTextView { return false }
                switch (Int(event.keyCode), modifiers) {
                case (kVK_Space, []):
                    guard self.library.player.isAvailable, !(responder is NSButton) else { return false }
                    // キーボードでボタンを選べる設定のときは、ボタンの「押す」をスペースに残す
                    if NSApp.isFullKeyboardAccessEnabled, !(responder === window || responder is NSTableView) { return false }
                    self.library.player.togglePlayback()
                    return true
                case (kVK_Delete, [.command]):
                    self.library.requestDeleteSelection()
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    // MARK: - 設定ウィンドウ（⌘,）

    @objc private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                styleMask: [.titled, .closable],
                backing: .buffered, defer: false
            )
            window.title = "設定"
            window.contentViewController = NSHostingController(rootView: SettingsView(model: settings))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("Settings")
            settingsWindow = window
        }
        settings.refresh()
        NSApp.setActivationPolicy(.regular)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        let closing = notification.object as? NSWindow
        if closing === libraryWindow {
            library.player.pause()
            stopMonitor()
        }
        // 自分のウィンドウが全部閉じたら、メニューバーだけの常駐に戻る
        let stillOpen = [libraryWindow, settingsWindow].contains { window in
            guard let window, window !== closing else { return false }
            return window.isVisible || window.isMiniaturized
        }
        if !stillOpen { NSApp.setActivationPolicy(.accessory) }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === libraryWindow { stopMonitor() }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === libraryWindow { startMonitorIfNeeded() }
    }

    // MARK: - 録音前の音量表示

    /// ウィンドウを開いていて録音していないとき、音量だけ測り始める。
    /// 権限をまだ求めていないうちは何もしない（権限は録音ボタンを押したときに求める）
    private func startMonitorIfNeeded() {
        guard case .idle = state, monitor == nil, monitorStartTask == nil else { return }
        guard let window = libraryWindow, window.isVisible, !window.isMiniaturized else { return }
        guard monitorFailures < Self.monitorFailureLimit else { return }
        guard CGPreflightScreenCaptureAccess(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }

        let generation = monitorGeneration
        let monitor = LevelMonitor()
        monitor.onStopped = { [weak self, weak monitor] in
            guard let monitor else { return }
            self?.monitorStopped(monitor)
        }
        monitorStartTask = Task {
            // 止めている途中のものがあれば、終わってから始める（取り込みを 2 つ同時に動かさない）
            await monitorStopTask?.value
            do {
                try await monitor.start(microphoneID: Microphones.selected()?.id)
            } catch {
                monitorStartTask = nil
                monitorFailures += 1
                Self.levelsLog.notice("音量の監視を始められない: \(error.localizedDescription, privacy: .public)")
                render()
                return
            }
            // 始めている間に録音が始まった・ウィンドウが閉じたなら捨てる
            guard generation == monitorGeneration, case .idle = state, self.monitor == nil else {
                await monitor.stop()
                monitorStartTask = nil
                render()
                return
            }
            monitorStartTask = nil
            // 始めた直後に止まった（スリープに入った直後など）。少し待って測り直す
            guard !monitor.isStopped else {
                monitorStopped(monitor, wasCurrent: false)
                return
            }
            self.monitor = monitor
            monitorFailures = 0
            Self.levelsLog.notice("音量の監視を開始")
            startLevelTimer()
            render()
        }
        render()
    }

    /// 音量表示の監視をやめる。止め終わるのを待つ必要があるとき（録音を始める直前）は返り値を await する
    @discardableResult
    private func stopMonitor() -> Task<Void, Never>? {
        monitorGeneration += 1
        // 録音中はタイマーは録音のもの（ウィンドウを閉じても録音のメーターと無音の見張りは続ける）
        if recorder == nil { stopLevelTimer() }
        // 始めている途中のものは、その Task が世代の違いを見て自分で止める
        let starting = monitorStartTask
        let previous = monitorStopTask
        guard let monitor else {
            if starting == nil { return previous }
            let task = Task {
                await previous?.value
                await starting?.value
            }
            monitorStopTask = task
            return task
        }
        self.monitor = nil
        library.levels.set(AudioLevels())
        Self.levelsLog.notice("音量の監視を停止")
        render()
        let task = Task {
            await previous?.value
            await starting?.value
            await monitor.stop()
        }
        monitorStopTask = task
        return task
    }

    /// マイクを選び直したとき。新しいマイクで測り直す
    private func restartMonitor() {
        monitorFailures = 0
        monitorRestarting = true
        let stopping = stopMonitor()
        Task {
            await stopping?.value
            monitorRestarting = false
            startMonitorIfNeeded()
        }
    }

    private func startLevelTimer() {
        levelTimer?.invalidate()
        let timer = Timer(timeInterval: Self.levelInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.levelTick() }
        }
        // メニューを開いている間も止めない
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
    }

    /// 録音中なら録音の、そうでなければ監視の音量を表示に渡す
    private func levelTick() {
        if let recorder {
            let levels = recorder.takeLevels()
            library.levels.set(levels)
            if case .recording(_, let clock) = state, !clock.isPaused {
                library.waveform.append(levels, elapsed: clock.elapsed())
            }
            if levels.hasSound {
                lastSoundAt = Date()
                warnedSilence = false
            }
        } else if let monitor {
            var levels = monitor.takeLevels()
            // ミュート中は録音しても無音になるので、録音前の表示も合わせる
            if isMuted { levels.mic = 0 }
            library.levels.set(levels)
        }
    }

    /// マイクのミュート。録音中は自分のトラックが無音になる。相手の音は録り続ける。起動し直すと解除
    private var isMuted = false {
        didSet {
            recorder?.isMuted = isMuted
            library.setMuted(isMuted)
        }
    }

    @objc private func toggleMute() {
        isMuted.toggle()
    }

    /// スリープや権限の取り消しで勝手に止まったとき。少し待って測り直す
    private func monitorStopped(_ stopped: LevelMonitor, wasCurrent: Bool = true) {
        if wasCurrent {
            guard stopped === monitor else { return }
            monitor = nil
            stopLevelTimer()
        }
        monitorFailures += 1
        Self.levelsLog.notice("音量の監視が止まった（\(self.monitorFailures) 回目）")
        render()
        Task {
            try? await Task.sleep(for: .seconds(5))
            startMonitorIfNeeded()
        }
    }

    /// コピー＆ペーストや ⌘W など、標準のキー操作を効かせるためのメニュー。
    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        func submenu(_ title: String, _ items: [(String, Selector, String, NSEvent.ModifierFlags)?]) {
            let menu = NSMenu(title: title)
            for item in items {
                guard let (label, action, key, modifiers) = item else {
                    menu.addItem(.separator())
                    continue
                }
                let entry = menu.addItem(withTitle: label, action: action, keyEquivalent: key)
                entry.keyEquivalentModifierMask = modifiers
            }
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
        }

        submenu("Tsugumi", [
            ("アップデートを確認…", #selector(checkForUpdates), "", []),
            nil,
            ("設定…", #selector(showSettings), ",", .command),
            nil,
            ("Tsugumi を終了", #selector(NSApplication.terminate(_:)), "q", .command),
        ])
        submenu("編集", [
            ("取り消す", Selector(("undo:")), "z", .command),
            ("やり直す", Selector(("redo:")), "z", [.command, .shift]),
            nil,
            ("カット", #selector(NSText.cut(_:)), "x", .command),
            ("コピー", #selector(NSText.copy(_:)), "c", .command),
            ("ペースト", #selector(NSText.paste(_:)), "v", .command),
            ("すべてを選択", #selector(NSText.selectAll(_:)), "a", .command),
        ])
        submenu("ウインドウ", [
            ("閉じる", #selector(NSWindow.performClose(_:)), "w", .command),
            ("しまう", #selector(NSWindow.performMiniaturize(_:)), "m", .command),
        ])
        return main
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 文字起こしの途中なら止める。次回起動時に続きから再開する
        pipeline.cancelAll()
        // 停止の最中なら、ファイルを閉じ終えてから終わる
        if case .stopping = state, let stopTask {
            Task {
                await stopTask.value
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        guard case .recording(var session, _) = state, let recorder else { return .terminateNow }

        // 録音中・一時停止中に終了されたら、ファイルを閉じてから終わる
        state = .stopping
        notifier.removePausedNotice()
        let pending = switchTask
        Task {
            await pending?.value
            await recorder.stop()
            if let onDisk = Session.load(folder: session.folder) { session.meta.title = onDisk.meta.title }
            session.meta.status = .recorded
            try? session.save()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// 前回、録音中や文字起こし中に終わってしまった分を拾い直す。
    private func resumeUnfinished() {
        // 名前だけ付いていてフォルダ名が古いままの録音を合わせる。文字起こしに回る可能性があるものは触らない
        for session in store.sessions(with: [.done, .failed, .cancelled]) {
            _ = try? store.renameFolder(of: session)
        }
        var crashed = false
        let queuedBefore = Set(UserDefaults.standard.stringArray(forKey: Self.queuedKey) ?? [])
        for var session in store.sessions(with: [.recording, .recorded]) {
            if session.meta.status == .recording { crashed = true }
            session.meta.status = .recorded
            try? session.save()
            // 自動のときは全部。手動のときは、前回頼んであったものだけ
            if autoTranscribe || queuedBefore.contains(session.folder.path) {
                pipeline.enqueue(session)
            } else {
                pipeline.makeListeningCopy(for: session)
            }
        }
        // Imports from before copies were kept: make one while the original is still there
        for session in store.sessions(with: [.done, .failed, .cancelled])
        where session.meta.source == .imported && Wav.fileSize(session.folder.appendingPathComponent(Session.audioFile)) == 0 {
            pipeline.makeListeningCopy(for: session)
        }
        if crashed {
            notifier.notify(
                title: "前回の録音が途中で終わっていました",
                body: autoTranscribe ? "残っていた音声を文字起こししています。" : "残っていた音声は一覧にあります。"
            )
        }
    }

    // MARK: - 録音

    @objc private func toggleRecording() {
        switch state {
        case .idle: startRecording()
        case .recording: stopRecording()
        case .starting, .stopping: break
        }
    }

    private func startRecording() {
        guard case .idle = state else { return }
        guard CGPreflightScreenCaptureAccess() else {
            // 先にこちらの説明を出し、閉じてから macOS の許可画面を出す。
            // 同時に出すと macOS の画面がこちらの裏に隠れ、こちらをクリックした拍子に最背面へ行ってしまう
            // macOS の許可画面は最初の1回しか出ない。2回目以降はシステム設定へ案内する
            let askedBefore = UserDefaults.standard.bool(forKey: Self.screenCaptureAskedKey)
            let alert = NSAlert()
            alert.messageText = "「画面収録とシステムオーディオ録音」の許可が必要です"
            alert.informativeText = askedBefore
                ? "Mac から出る音を録るために使います。画面は記録しません。\n\nシステム設定 > プライバシーとセキュリティ > 画面収録とシステムオーディオ録音 で Tsugumi をオンにして、Tsugumi を起動し直してください。"
                : "Mac から出る音を録るために使います。画面は記録しません。\n\nOK を押すと macOS の許可画面が出ます。許可したら Tsugumi を起動し直してください。"
            alert.addButton(withTitle: askedBefore ? "システム設定を開く" : "OK")
            alert.addButton(withTitle: askedBefore ? "キャンセル" : "システム設定を開く")
            NSApp.activate(ignoringOtherApps: true)
            let response = alert.runModal()
            let openSettings = askedBefore ? response == .alertFirstButtonReturn : response == .alertSecondButtonReturn
            if openSettings {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            } else if !askedBefore {
                UserDefaults.standard.set(true, forKey: Self.screenCaptureAskedKey)
                CGRequestScreenCaptureAccess()
            }
            return
        }

        state = .starting
        render()
        Task {
            // 音量表示の取り込みは録音と同じ経路なので、録音のものに置き換える
            await stopMonitor()?.value
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                state = .idle
                render()
                showAlert(
                    title: "マイクの許可が必要です",
                    message: "システム設定 > プライバシーとセキュリティ > マイク で Tsugumi をオンにしてください。"
                )
                startMonitorIfNeeded()
                return
            }
            do {
                var session = try store.create(source: .recording, startedAt: Date())
                session.meta.microphone = Microphones.current()?.name
                try session.save()
                let recorder = Recorder()
                recorder.isMuted = isMuted
                recorder.onInterrupted = { [weak self] _, recorded in self?.recordingInterrupted(recorded: recorded) }
                recorder.onWriteError = { [weak self] error in
                    // 止めてから知るのでは遅い（マイクを替えれば残りは録れる）
                    self?.notifier.notify(title: "録音の一部を書き込めませんでした", body: error.localizedDescription)
                }
                do {
                    try await recorder.start(folder: session.folder, microphoneID: Microphones.selected()?.id)
                    // 始めた直後に取り込みが止まっていたら、録音中にしない（止まった合図はこの時点では受けていない）
                    guard await recorder.isCapturing else { throw TsugumiError.message("取り込みがすぐに止まりました") }
                } catch {
                    await recorder.stop()
                    try? FileManager.default.removeItem(at: session.folder)
                    throw error
                }
                self.recorder = recorder
                let since = Date()
                state = .recording(session, clock: RecordingClock(since: since))
                pausedBySystem = false
                lastSoundAt = since
                warnedSilence = false
                library.waveform.reset()
                // 音量の読み取りは開始時刻と同じ位相で刻む（一覧の読み直しの後に始めると、波形の枡とずれて新しい本が跳ぶ）
                startLevelTimer()
                library.reload()
                // 録音中に別の録音を見ることは少ないので、始めた録音の画面に移る
                library.selection = session.folder.path
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.recordingTick() }
                }
            } catch {
                state = .idle
                showAlert(title: "録音を開始できませんでした", message: error.localizedDescription)
                startMonitorIfNeeded()
            }
            render()
        }
    }

    /// 録音中、1秒ごと。長く無音なら知らせる（音量そのものは levelTick が渡す）
    private func recordingTick() {
        if recorder != nil, case .recording(_, let clock) = state, !clock.isPaused {
            if !warnedSilence, Date().timeIntervalSince(lastSoundAt) > Self.silenceWarningAfter {
                warnedSilence = true
                notifier.notify(
                    title: "5分間、音が届いていません",
                    body: isMuted
                        ? "相手の音が入っていません。音が Mac から出ているかを確認してください。マイクはミュート中です。"
                        : "相手の音もマイクの音も入っていません。マイクの選択と、音が Mac から出ているかを確認してください。"
                )
            }
        }
        render()
    }

    private func stopRecording() {
        guard case .recording(let session, _) = state, let recorder else { return }
        state = .stopping
        timer?.invalidate()
        stopLevelTimer()
        pausedBySystem = false
        notifier.removePausedNotice()
        render()
        let pending = switchTask
        stopTask = Task {
            await pending?.value
            // 書き込みエラーは起きた時点で知らせてある（onWriteError）
            _ = await recorder.stop()
            finishRecording(session)
        }
    }

    // MARK: - 一時停止と再開

    @objc private func togglePause() {
        guard case .recording(_, let clock) = state else { return }
        if clock.isPaused { resumeRecording() } else { pauseRecording() }
    }

    /// 前の切り替えが終わってから work を行う
    private func enqueueSwitch(_ work: @escaping @MainActor () async -> Void) {
        let previous = switchTask
        switchTask = Task {
            await previous?.value
            await work()
        }
    }

    private func pauseRecording() {
        enqueueSwitch { [weak self] in
            guard let self, case .recording(let session, var clock) = self.state, !clock.isPaused,
                  let recorder = self.recorder else { return }
            // 表示はすぐ止める。長さは書き終えたファイルで合わせ直す
            clock.pause(recorded: clock.elapsed())
            self.state = .recording(session, clock: clock)
            self.stopLevelTimer()
            self.library.levels.set(AudioLevels())
            self.render()
            let recorded = await recorder.pause()
            self.settlePause(session, recorded: recorded)
        }
    }

    /// 一時停止したときの経過時間を、ファイルに書けた長さに合わせる
    private func settlePause(_ session: Session, recorded: TimeInterval) {
        guard case .recording(let current, var clock) = state, current.folder == session.folder, clock.isPaused else { return }
        clock.pause(recorded: recorded)
        state = .recording(session, clock: clock)
        library.waveform.truncate(to: recorded)
        render()
    }

    private func resumeRecording() {
        enqueueSwitch { [weak self] in
            guard let self, case .recording(let session, let clock) = self.state, clock.isPaused,
                  let recorder = self.recorder else { return }
            self.resumeInFlight = true
            defer { self.resumeInFlight = false }
            let interruptionsBefore = self.interruptions
            do {
                try await recorder.resume(microphoneID: Microphones.selected()?.id)
            } catch {
                // 切り替えの列の外で出す（閉じるまで停止や終了が待たされないように）
                Task { @MainActor in self.showAlert(title: "録音を再開できませんでした", message: error.localizedDescription) }
                return
            }
            guard case .recording(let current, _) = self.state, current.folder == session.folder else { return }
            // 始めた直後に取り込みが止まっていたら、一時停止のまま（止まったことは recordingInterrupted が受ける）
            guard await recorder.isCapturing else {
                if !Self.screenIsLocked { self.noticePaused() }
                return
            }
            // 確かめている間に止まった合図が来ていたら、一時停止のまま
            guard self.interruptions == interruptionsBefore else {
                if !Self.screenIsLocked { self.noticePaused() }
                return
            }
            guard case .recording(let latest, var resumed) = self.state, latest.folder == session.folder else { return }
            resumed.resume()
            self.state = .recording(session, clock: resumed)
            self.pausedBySystem = false
            self.notifier.removePausedNotice()
            self.lastSoundAt = Date()
            self.warnedSilence = false
            self.startLevelTimer()
            self.render()
        }
    }

    /// スリープや画面のロックで、取り込みが勝手に止まったとき。そこまでの音声は書いてあり、再開すれば同じ録音に続ける
    private func recordingInterrupted(recorded: TimeInterval) {
        interruptions += 1
        guard case .recording(let session, var clock) = state else { return }
        let wasPaused = clock.isPaused
        clock.pause(recorded: recorded)
        state = .recording(session, clock: clock)
        stopLevelTimer()
        library.levels.set(AudioLevels())
        library.waveform.truncate(to: recorded)
        render()
        guard !wasPaused else { return }
        if Self.screenIsLocked {
            pausedBySystem = true
        } else {
            noticePaused()
        }
    }

    /// 画面のロック・スリープ・ユーザーの切り替えで一時停止する。戻ってきても自動では再開しない
    private func observeSystemPause() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let away: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.willSleepNotification),
            (workspace, NSWorkspace.sessionDidResignActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsLocked")),
        ]
        let back: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
            (distributed, Notification.Name("com.apple.screenIsUnlocked")),
        ]
        for (center, name) in away {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let name = notification.name.rawValue
                MainActor.assumeIsolated { self?.systemWentAway(name) }
            }
        }
        for (center, name) in back {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let name = notification.name.rawValue
                MainActor.assumeIsolated { self?.systemCameBack(name) }
            }
        }
    }

    private func systemWentAway(_ reason: String) {
        guard case .recording(_, let clock) = state else { return }
        Self.recordingLog.notice("一時停止の合図: \(reason, privacy: .public)")
        // 再開の途中に来たものも止める（一時停止の処理は、その時の状態を見てから止める）
        guard !clock.isPaused || resumeInFlight else { return }
        pausedBySystem = true
        pauseRecording()
    }

    private func systemCameBack(_ reason: String) {
        guard pausedBySystem, case .recording(_, let clock) = state, clock.isPaused else { return }
        // 起きてもロック画面のままなら、ロックが解けてから知らせる。
        // ロック解除の合図そのものは、ロック状態の読み取りが追いつく前に届くことがあるので見ない
        if reason != "com.apple.screenIsUnlocked", Self.screenIsLocked { return }
        Self.recordingLog.notice("戻ってきた: \(reason, privacy: .public)")
        pausedBySystem = false
        noticePaused()
    }

    private func noticePaused() {
        guard case .recording(let session, let clock) = state else { return }
        notifier.notifyPaused(body: "\(Self.clock(clock.elapsed())) まで録音済み", folder: session.folder)
    }

    private static let recordingLog = Logger(subsystem: "io.github.kumabeam.tsugumi", category: "recording")

    private static var screenIsLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return info["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func finishRecording(_ recorded: Session) {
        var session = recorded
        recorder = nil
        // 録音中に付けられた名前を、録音開始時の内容で上書きしない
        if let onDisk = Session.load(folder: session.folder) { session.meta.title = onDisk.meta.title }
        session.meta.status = .recorded
        try? session.save()
        try? WaveformFile.save(library.waveform.peaks, to: session.folder)
        // 録音中に付けられた名前にフォルダ名を合わせる。文字起こしがフォルダを使い始める前に済ませる
        let wasSelected = library.selection == recorded.folder.path
        if let moved = try? store.renameFolder(of: session) { session = moved }
        state = .idle
        if autoTranscribe {
            pipeline.enqueue(session)
        } else {
            // 文字起こしは後回しでも、すぐ聞き返せるようにする
            pipeline.makeListeningCopy(for: session)
        }
        library.reload(selecting: wasSelected ? session.folder.path : nil)
        render()
        startMonitorIfNeeded()
    }

    // MARK: - ファイル取り込み

    @objc private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
        panel.message = "文字起こしする音声・動画ファイルを選んでください"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }

    private func importFiles(_ urls: [URL]) {
        var rejected: [String] = []
        var imported: [Session] = []
        // Transcribing next to a live capture competes with it for the CPU, so imports wait for the recording to end
        var isIdle = false
        if case .idle = state { isIdle = true }
        for url in urls {
            guard AudioImporter.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                rejected.append(url.lastPathComponent)
                continue
            }
            // 会議の日時は、録音ファイルが作られた日時とみなす
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
            do {
                let session = try store.create(source: .imported, startedAt: created, originalFile: url)
                imported.append(session)
                if isIdle {
                    pipeline.enqueue(session)
                } else {
                    heldImports.append(session.folder.path)
                    // The copy is cheap to make, and with it the original can be removed before the recording ends
                    pipeline.makeListeningCopy(for: session)
                }
            } catch {
                showAlert(title: "取り込めませんでした", message: error.localizedDescription)
            }
        }
        library.reload()
        // Show the progress of what was just handed over. While recording, the recording screen stays in front
        if isIdle, !library.player.isPlaying, let first = imported.first { library.selection = first.folder.path }
        render()
        if !rejected.isEmpty {
            showAlert(title: "対応していない形式です", message: rejected.joined(separator: "\n"))
        }
    }

    private func releaseHeldImports() {
        let held = heldImports
        heldImports = []
        for path in held {
            guard let session = Session.load(folder: URL(fileURLWithPath: path)), session.meta.source == .imported,
                  session.meta.status == .recorded, !pipeline.isQueued(folder: session.folder) else { continue }
            pipeline.enqueue(session)
        }
    }

    /// 付けた名前にフォルダ名を合わせて一覧を読み直す。フォルダの中を使っている最中なら名前は触らない
    @discardableResult
    private func syncFolderName(_ session: Session) -> Session {
        // 名前は作業の間に変わっていることがあるので、ディスクの内容で付ける。
        // 消されて同じフォルダ名で別の録音が始まっていたら触らない
        guard !pipeline.isQueued(folder: session.folder), !pipeline.isPreparing(folder: session.folder),
              let onDisk = Session.load(folder: session.folder), onDisk.meta.status != .recording,
              abs(onDisk.meta.startedAt.timeIntervalSince(session.meta.startedAt)) < 1,
              let moved = try? store.renameFolder(of: onDisk) else {
            library.reload()
            return session
        }
        if let index = heldImports.firstIndex(of: session.folder.path) { heldImports[index] = moved.folder.path }
        library.reload(selecting: library.selection == session.folder.path ? moved.folder.path : nil)
        return moved
    }

    private func transcriptionFinished(_ finished: Session, error: Error?) {
        // 文字起こし中に付けられた名前にフォルダ名を合わせる
        let session = syncFolderName(finished)
        // 自分で止めたものは知らせない
        guard session.meta.status != .cancelled else { return }
        if let error {
            notifier.notify(title: "文字起こしに失敗しました", body: error.localizedDescription, openFolder: session.folder)
        } else {
            let length = TranscriptFormatter.durationText(session.meta.durationSeconds ?? 0)
            notifier.notify(
                title: "文字起こしが終わりました",
                body: "\(session.folder.lastPathComponent)（\(length)）",
                openFolder: session.folder
            )
        }
    }

    // MARK: - 会議の検知

    /// - Parameter started: 新しくマイクを使い始めたアプリの pid
    private func micActivityChanged(_ started: Set<pid_t>) {
        let log = Logger(subsystem: "io.github.kumabeam.tsugumi", category: "meeting")
        guard !started.isEmpty else { return }
        guard UserDefaults.standard.bool(forKey: Self.detectKey) else { log.notice("検知はオフ"); return }
        guard case .idle = state else { log.notice("録音中なので無視"); return }
        Task {
            // 音声入力など一瞬だけの使用で通知しないよう、少し待って、同じアプリがまだ使っているか確かめる
            try? await Task.sleep(for: .seconds(3))
            guard micMonitor.isUsingInput(started) else { log.notice("3秒以内に使い終わったので無視"); return }
            guard case .idle = state else { log.notice("録音が始まっていたので無視"); return }
            guard Date().timeIntervalSince(lastMeetingNotice) > 60 else { log.notice("前の通知から60秒以内なので無視"); return }
            lastMeetingNotice = Date()
            log.notice("会議の開始を通知")
            notifier.notifyMeetingDetected()
        }
    }

    // MARK: - メニューバーの表示

    private func render() {
        if case .idle = state, !heldImports.isEmpty { releaseHeldImports() }
        // 一時停止中はマイクを選び直せる（外れたマイクの代わりを選んでから再開できるように）
        switch state {
        case .idle: settings.isRecording = false
        case .recording(_, let clock): settings.isRecording = !clock.isPaused
        case .starting, .stopping: settings.isRecording = true
        }
        if case .recording(let session, let clock) = state {
            library.setRecording(clock: clock, folder: session.folder.path)
        } else {
            library.setRecording(clock: nil, folder: nil)
        }
        // メーターは、録音中か、録音前の監視が動いている間だけ出す
        // 測り直している短い間も出したままにする（消すと録音ボタンの位置が動くため）
        let live: Bool
        if case .idle = state {
            live = monitor != nil || monitorStartTask != nil || monitorRestarting
        } else {
            live = true
        }
        library.levels.setLive(live)
        if !live { library.levels.set(AudioLevels()) }
        library.setTranscribing(id: pipeline.current?.folder.path, progress: pipeline.progress)
        // 録音中と文字起こし中は放置でスリープさせない。状態から毎回導いて、放し忘れを作らない
        switch state {
        case .idle:
            sleepGuard.set(active: pipeline.current != nil, reason: "transcribing")
        case .recording(_, let clock) where clock.isPaused:
            sleepGuard.set(active: pipeline.current != nil, reason: "transcribing")
        default:
            sleepGuard.set(active: true, reason: "recording")
        }
        var queued = Set(pipeline.waiting.map(\.folder.path))
        if let current = pipeline.current { queued.insert(current.folder.path) }
        library.setQueued(queued)
        // A held import counts as in use: renaming its folder now would lose track of it
        library.setBusy(queued.union(pipeline.preparingFolders).union(heldImports))
        // Held imports are remembered too, so quitting mid-recording does not drop the request
        let remembered = queued.union(heldImports)
        if remembered != savedQueue {
            savedQueue = remembered
            UserDefaults.standard.set(Array(remembered).sorted(), forKey: Self.queuedKey)
        }

        guard let button = statusItem.button else { return }
        var image = MenuBarIcon.image()
        var title = ""

        switch state {
        case .recording(_, let clock):
            if !clock.isPaused { image = MenuBarIcon.image(tint: .systemRed) }
            title = " " + Self.clock(clock.elapsed())
        case .starting, .stopping:
            break
        case .idle:
            if case .downloading(let received, let total) = models.state {
                if let arrow = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "Tsugumi") {
                    arrow.isTemplate = true
                    image = arrow
                }
                title = total > 0 ? " \(Int(Double(received) / Double(total) * 100))%" : ""
            } else if pipeline.isBusy {
                title = " \(pipeline.progress)%"
            }
        }

        button.image = image
        button.title = title
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        func add(_ title: String, _ action: Selector?, key: String = "", checked: Bool = false) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            item.state = checked ? .on : .off
            if !key.isEmpty { item.keyEquivalentModifierMask = [.control, .option, .command] }
            menu.addItem(item)
        }

        switch state {
        case .recording(_, let clock):
            if clock.isPaused {
                add("一時停止中 \(Self.clock(clock.elapsed()))", nil)
                add("録音を再開", #selector(togglePause))
            } else {
                add("録音中 \(Self.clock(clock.elapsed()))", nil)
                add("録音を一時停止", #selector(togglePause))
            }
            add("録音を停止", #selector(toggleRecording), key: "r")
        case .starting:
            add("録音を準備中…", nil)
        case .stopping:
            add("録音を保存中…", nil)
        case .idle:
            add("録音を開始", #selector(toggleRecording), key: "r")
        }
        add("マイクをミュート", #selector(toggleMute), checked: isMuted)
        if let modelText = models.progressText {
            add(modelText, nil)
            if case .failed = models.state { add("モデルの取得をやり直す", #selector(retryModelDownload)) }
        } else if pipeline.isBusy {
            let rest = pipeline.pendingCount > 1 ? "（残り\(pipeline.pendingCount)件）" : ""
            add("文字起こし中 \(pipeline.progress)%\(rest)", nil)
            if pipeline.current != nil { add("文字起こしを中止", #selector(cancelTranscription)) }
        }

        menu.addItem(.separator())
        add("録音一覧を開く", #selector(openLibrary))
        add("ファイルから文字起こし…", #selector(chooseFiles))
        let pending = pendingSessions().count
        if pending > 0 {
            add("未処理の文字起こしを始める（\(pending)件）", #selector(transcribePending))
        }
        let failed = store.sessions(with: [.failed]).count
        if failed > 0 {
            add("失敗した文字起こしをやり直す（\(failed)件）", #selector(retryFailed))
        }

        menu.addItem(.separator())
        add("設定…", #selector(showSettings))
        add("Tsugumi を終了", #selector(quit))
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - メニューの操作

    @objc private func retryModelDownload() {
        models.retry()
    }

    @objc private func cancelTranscription() {
        guard let current = pipeline.current else { return }
        pipeline.cancel(folder: current.folder)
    }

    @objc private func retryFailed() {
        store.sessions(with: [.failed]).forEach(retry)
    }

    /// 録音は終わっているが、文字起こしをまだ頼んでいないもの
    private func pendingSessions() -> [Session] {
        store.sessions(with: [.recorded]).filter { !pipeline.isQueued(folder: $0.folder) }
    }

    @objc private func transcribePending() {
        pendingSessions().forEach(retry)
    }

    private func retry(_ failed: Session) {
        // すでに処理中か順番待ちなら二重に入れない
        guard !pipeline.isQueued(folder: failed.folder) else { return }
        var session = failed
        session.meta.status = .recorded
        session.meta.error = nil
        try? session.save()
        pipeline.enqueue(session)
        library.reload()
    }

    @objc private func changeBaseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = store.baseFolder
        panel.message = "録音と文字起こしの保存先を選んでください"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            store.setBaseFolder(url)
            settings.baseFolder = url
            library.reload()
        }
    }

    @objc private func checkForUpdates() {
        updater.check()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

/// メニューバーのアイコンに重ねる透明な受け皿。ファイルのドロップだけを受け、クリックは下のボタンに通す。
private final class DropView: NSView {
    var onDrop: (([URL]) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) は使いません")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func fileURLs(_ sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}
