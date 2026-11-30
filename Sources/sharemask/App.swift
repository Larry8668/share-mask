import AppKit
import CGSPrivate
import UniformTypeIdentifiers
import ApplicationServices
import Carbon
import ServiceManagement
import ScreenCaptureKit

@main
enum Main {
    static var signalSources: [DispatchSourceSignal] = []
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        Log.start(role: args.first == "--probe" ? "probe" : "app")
        if args.first == "--probe" {
            exit(Probe.run(arguments: Array(args.dropFirst())))
        }
        if args.contains("--help") || args.contains("-h") {
            print("sharemask [--demo] [--probe ...]\n  --demo   add the M1 hard-coded pixellate rect (100,100,400,300)\n  --probe  CLI display diagnostics (see Probe.swift)")
            exit(0)
        }

        // Invariant 4: create the virtual display BEFORE anything enumerates displays
        // (NSApplication init, NSScreen, SCShareableContent). Reading the main display's mode
        // is the one unavoidable query; mode reporting for the virtual display is only needed
        // by the `--probe <id>` child process anyway.
        let tl = Date()
        let launch = Launch.createVirtualDisplayEarly()
        Log.info("startup: launch checks \(Int(Date().timeIntervalSince(tl) * 1000)) ms")

        // SIGTERM/SIGINT (pkill, the Homebrew update script, logout) → a normal quit, so the proxy
        // display is released and any TV mirroring we switched off is restored.
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { Log.info("signal \(sig)"); AppDelegate.shared?.handleTerminationSignal() ?? NSApp.terminate(nil) }
            src.resume()
            Main.signalSources.append(src)
        }
        // One sharemask at a time (the keep-alive agent and a manual launch could otherwise overlap).
        // Wait briefly for a quitting instance (relaunch / agent handover) before giving up.
        let me = getpid()
        // LaunchServices keeps listing a killed process for a few seconds, so confirm each candidate
        // is really alive (kill(pid, 0)) — otherwise every relaunch after a force-quit waited 3 s,
        // leaving locked apps unprotected meanwhile.
        func others() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.app")
                .filter { $0.processIdentifier != me && !$0.isTerminated && kill($0.processIdentifier, 0) == 0 }
        }
        let t0 = Date()
        var waited = 0.0
        while !others().isEmpty && waited < 3 { Thread.sleep(forTimeInterval: 0.1); waited += 0.1 }
        if waited > 0 { Log.info("startup: waited \(Int(Date().timeIntervalSince(t0) * 1000)) ms for a previous instance to exit") }
        if let other = others().first {
            Log.info("another sharemask (pid \(other.processIdentifier)) is running; exiting")
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate(launch: launch, demo: args.contains("--demo"))
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// Result of the pre-AppKit launch step.
struct Launch {
    var source: SourceDisplay
    var spec: VirtualDisplay.Spec
    var error: String?

    /// Verifies the private API and computes the proxy display spec. The display itself is created
    /// on demand by the pipeline when capture starts (so no hidden screen exists outside meetings).
    /// Consequence of creating it after AppKit enumerated displays: CGDisplayCopyDisplayMode returns
    /// NULL for it in this process. Nothing here needs it (bounds/pixels still work; --probe <id>
    /// runs as a child process).
    static func createVirtualDisplayEarly() -> Launch {
        let source = SourceDisplay.current()
        let spec = VirtualDisplay.Spec.forSource(pixelsWide: Int(source.geometry.pixelSize.width),
                                                 pixelsHigh: Int(source.geometry.pixelSize.height))
        do {
            try VirtualDisplay.checkAPI()
            return Launch(source: source, spec: spec, error: nil)
        } catch {
            return Launch(source: source, spec: spec, error: "\(error)")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var launch: Launch
    private let demo: Bool
    private var menuBar: MenuBar!
    private var pipeline: Pipeline?
    private let config = ConfigStore()
    private let hotkeys = Hotkeys()
    private let tracker = WindowTracker()
    private let hud = StatusHUD()
    private var pointerGuard: PointerGuard?
    private var picker: RegionPicker?
    private var meetings: MeetingCoordinator?
    private let preview = PreviewWindow()
    private let recorder = HotkeyRecorder()
    private let updates = UpdateChecker()
    private let keysPanel = KeysPanel()
    private let welcome = WelcomeWindow()
    private let notifications = NotificationWatcher()
    private var menuNeedsFullRefresh = true

    /// Notification banners only matter while capturing (share masks) or when locked apps'
    /// previews are hidden; otherwise the watcher doesn't run at all.
    private func updateNotificationWatcherNeed() {
        let capturing = pipeline.map { $0.state == .running || $0.state == .starting } ?? false
        let covering = locker.isActive && locker.config.anyHidesNotifications
        notifications.needed = capturing || covering
    }
    private var isNewUser = false
    let model = AppModel()
    private lazy var mainWindow = MainWindowController(model: model)
    /// Marker left by an instance that handed over to the keep-alive agent after the user opened
    /// sharemask by hand, so the agent's instance knows to show the window.
    static let showWindowMarker = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/sharemask-show-window")
    private var sessionKeysOn = false
    private var shownKeysThisLaunch = false
    private var knownExternals: Set<String> = []
    private let alerts = PromptPanel()
    private var options = ResolveOptions() { didSet { pipeline?.options = effectiveOptions; refreshMenu(); updateHUD() } }
    /// "Show only this app" (What others see / app window): everything else is hidden. For this run
    /// only: a forgotten choice must not silently narrow the next meeting's share.
    private var showOnlyApp: String? {
        didSet { pipeline?.options = effectiveOptions; refreshMenu(); updateHUD(); preview.sync(showOnly: showOnlyApp, hiddenStyle: hiddenStyle) }
    }
    /// How the hidden part is masked: "blur" or "black" (remembered).
    private var hiddenStyle = UserDefaults.standard.string(forKey: "hiddenStyle") ?? "blur" {
        didSet {
            UserDefaults.standard.set(hiddenStyle, forKey: "hiddenStyle")
            pipeline?.options = effectiveOptions; refreshMenu(); preview.sync(showOnly: showOnlyApp, hiddenStyle: hiddenStyle)
        }
    }
    /// Session options plus App lock's apps masked whole-window in shares.
    private var effectiveOptions: ResolveOptions {
        var o = options
        if locker.isActive { o.forceMasked = Set(locker.config.apps) }
        if let b = showOnlyApp { o.showOnly = [b] }
        o.blanketMode = hiddenStyle == "black" ? .solid(color: .black) : .blur(radius: 40)
        if !notifications.unreadable { o.notificationBanners = notifications.banners.map { $0.frame } }
        return o
    }
    private var refreshTimer: Timer?
    private var permissionMissing = false
    private var pointerGuardEnabled = true
    private var hudEnabled = false

    init(launch: Launch, demo: Bool) {
        self.launch = launch
        self.demo = demo
    }

    static weak var shared: AppDelegate?
    let locker = AppLocker()
    /// Set after the user authenticated a quit, for shutdown/logout, and for our own relaunch/update.
    private var quitAllowed = false
    /// Last app in front other than sharemask (menu clicks don't change it for an accessory app, but be safe).
    private var previousFrontApp: NSRunningApplication? {
        let f = NSWorkspace.shared.frontmostApplication
        return f?.bundleIdentifier == Bundle.main.bundleIdentifier ? lastOtherFront : f
    }
    private var lastOtherFront: NSRunningApplication?

    /// Captured before anything else so the launch Apple event is still current.
    private lazy var launchedByUserAtStart: Bool = launchedByUser

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        _ = launchedByUserAtStart
        Log.info("startup: AppKit ready")
        // App lock first: a relaunch after a force-quit must re-hide locked apps immediately.
        locker.onChange = { [weak self] in self?.syncLockState() }
        locker.start()
        if locker.settingsUnreadable {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.offerLockSettingsRetry() }
        }
        notifications.onChange = { [weak self] _ in
            guard let self = self else { return }
            self.pipeline?.options = self.effectiveOptions
        }
        syncNotificationCovers()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, a.bundleIdentifier != Bundle.main.bundleIdentifier {
                self?.lastOtherFront = a
            }
        }
        if CommandLine.arguments.contains("--no-auto-touchid") { locker.card.autoPrompt = false }   // tests
        if handOverToKeepAliveIfNeeded() { return }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            self?.quitAllowed = true
            Log.info("logout/shutdown: quit allowed")
        }
        menuBar = MenuBar(actions: .init(
            toggleProxy: { [weak self] in self?.toggleProxy() },
            panic: { [weak self] in self?.togglePanic() },
            toggleRegions: { [weak self] in self?.toggleRegions() },
            pick: { [weak self] in self?.pickRegion() },
            pickFor: { [weak self] pid, bundleID in self?.pickRegion(pid: pid, bundleID: bundleID) },
            removeApp: { [weak self] bundleID in
                do { try self?.config.removeApp(bundleID: bundleID) } catch { self?.alert("Could not update presets.json", "\(error)") }
            },
            toggleMask: { [weak self] key in self?.toggleMask(key) },
            toggleAllowlist: { [weak self] in self?.toggleAllowlist() },
            togglePreview: { [weak self] in self?.togglePreview() },
            endShare: { [weak self] in self?.endShare(confirm: true) },
            dumpWindows: { [weak self] in self?.dumpWindows() },
            changeHotkey: { [weak self] name in self?.changeHotkey(name) },
            toggleLoginItem: { [weak self] in self?.toggleLoginItem() },
            openPresets: { NSWorkspace.shared.open(ConfigStore.fileURL) },
            openLogs: { NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL]) },
            reloadPresets: { [weak self] in self?.config.reload() },
            togglePointerGuard: { [weak self] in self?.togglePointerGuard() },
            toggleHUD: { [weak self] in self?.toggleHUD() },
            openScreenRecordingSettings: {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            },
            relaunch: { [weak self] in self?.relaunch() },
            bringBackStrays: { [weak self] in self?.bringBackStrays() },
            chooseScreen: { [weak self] id in self?.chooseScreen(id) },
            appLock: { [weak self] c, arg in self?.appLockCommand(c, arg) },
            showWelcome: { [weak self] in self?.welcome.show() },
            openMain: { [weak self] in self?.mainWindow.show() },
            present: { [weak self] tv, mirror in self?.present(tv: tv, mirror: mirror) },
            stopPresenting: { [weak self] in self?.stopPresenting() },
            showKeys: { [weak self] in self?.keysPanel.show(on: self?.launch.source.id ?? CGMainDisplayID()) },
            checkUpdates: { [weak self] in self?.updates.check(manual: true) },
            updateNow: { [weak self] in self?.updateNowGuarded() },
            copyUpdateCommand: { [weak self] in self?.updates.copyCommand() },
            openReleasePage: { [weak self] in self?.updates.openReleasePage() },
            toggleUpdateChecks: { [weak self] in self?.updates.enabled.toggle(); self?.refreshMenu() },
            removeDisplay: { [weak self] in self?.bringBackStrays(forceRemove: true) },
            quit: { NSApp.terminate(nil) }))
        menuBar.onMenuWillOpen = { [weak self] in self?.menuNeedsFullRefresh = true; self?.refreshMenu(); self?.refreshAppMenus() }

        updates.onChange = { [weak self] in self?.refreshMenu() }
        updates.start()
        isNewUser = WelcomeWindow.shouldShowAutomatically   // before presets.json gets created below
        config.onChange = { [weak self] cfg in self?.applyConfig(cfg) }
        config.onError = { [weak self] _ in self?.refreshMenu() }
        config.start()
        RunLoop.main.run(until: Date())   // deliver the initial onChange before building the pipeline

        if let err = launch.error {
            showFatal(err)
            refreshMenu()
            return
        }
        let p = Pipeline(source: savedSource() ?? launch.source, tracker: tracker)
        p.config = config.config
        p.options = effectiveOptions
        p.captureMode = Pipeline.CaptureMode(rawValue: config.config.captureMode) ?? .ask
        let mc = MeetingCoordinator(pipeline: p, prompt: alerts)
        mc.ignoreWatcher = { [weak p] in
            guard let p = p else { return false }
            return p.output != .proxy || p.recentlyReconfigured || AppDelegate.airPlayConnected
        }
        p.onSourceLost = { [weak self] in
            UserDefaults.standard.removeObject(forKey: "sourceScreen")
            Log.info("forgot remembered share screen (it disappeared)")
            self?.refreshMenu()
        }
        mc.mode = p.captureMode
        mc.calendarLookahead = config.config.calendarLookahead
        mc.onStatus = { [weak self] _ in self?.refreshMenu() }
        mc.screenChoices = { [weak self] in
            let screens = AppDelegate.shareableScreens()
            let sel = screens.firstIndex { $0.id == self?.pipeline?.source.id } ?? 0
            return (screens.map { $0.name }, sel)
        }
        mc.onChooseScreen = { [weak self] i in
            let screens = AppDelegate.shareableScreens()
            if i < screens.count { self?.chooseScreen(screens[i].id) }
        }
        meetings = mc
        if demo { p.setDemoRegions([CGRect(x: 100, y: 100, width: 400, height: 300)]) }
        p.onStateChange = { [weak self] _ in self?.refreshMenu(); self?.updateSessionKeys() }
        p.onStall = { [weak self] msg in self?.stallAlert(msg) }
        var snapDir = ProcessInfo.processInfo.environment["SHAREMASK_SNAPSHOT"]
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count { snapDir = CommandLine.arguments[i + 1] }
        if let dir = snapDir { p.snapshotDirectory = URL(fileURLWithPath: dir) }
        p.onPreview = { [weak self] img in
            guard let self = self, let p = self.pipeline else { return }
            self.preview.setStatus("\(p.panic ? "PANIC · " : "")\(self.options.allowlistMode ? "allowlist · " : "")\(self.preview.isFullQuality ? "\(Int(p.clock.summary().fps.rounded())) fps" : "preview")")
        }
        pipeline = p
        pointerGuard = PointerGuard(virtualDisplayID: { [weak p] in p?.guardedDisplayID }, sourceDisplayID: { [weak p] in p?.source.id ?? CGMainDisplayID() })
        p.onDisplayChange = { [weak self] up in
            if !up { self?.promptedStrayIDs.removeAll(); self?.strayCount = 0 }
            self?.refreshMenu()
            if up { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.checkStrays() } }
            self?.updatePickerWatch(up)
        }
        p.start()
        meetings?.start()

        knownExternals = Set(AppDelegate.externalScreens().map { AppDelegate.screenKey($0.id) })
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.screensChanged() }
        }
        // Capture can fail while the screens are asleep; try again as soon as they wake.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Log.info("screens woke up")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.pipeline?.retryCaptureNow("screens woke up"); self?.refreshMenu() }
        }
        welcome.onOpenMenu = { [weak self] in self?.menuBar.openMenu() }
        welcome.onFinished = { [weak self] in self?.mainWindow.show() }
        wireModelActions()
        mainWindow.onWillShow = { [weak self] in self?.updateModel() }
        mainWindow.nextFocus = { [weak self] in
            guard let self = self else { return nil }
            let prev = self.lastOtherFront
            Log.info("main window closed: previous app was \(prev?.bundleIdentifier ?? "none") (locked: \(prev?.bundleIdentifier.map { self.locker.isLocked($0) } ?? false))")
            if let b = prev?.bundleIdentifier, self.locker.isLocked(b) {
                Log.info("main window closed: \(b) is locked, focusing Finder instead of popping its lock card")
                return NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            }
            return prev
        }
        NSApp.mainMenu = AppDelegate.makeMainMenu()
        welcome.onRelaunch = { [weak self] in self?.relaunch() }
        if CommandLine.arguments.contains("--show-main") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.mainWindow.show() }
        } else if isNewUser || CommandLine.arguments.contains("--welcome") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.welcome.show() }
        } else if launchedByUserAtStart || CommandLine.arguments.contains("--show-main") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.mainWindow.show() }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-main"), i + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if let n = self?.mainWindow.windowNumber { WindowSnapshot.capture(windowNumber: n, to: path) }
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--welcome-pages"), i + 1 < CommandLine.arguments.count {
            // test: snapshot each onboarding page: --welcome-pages DIR
            let dir = CommandLine.arguments[i + 1]
            for page in 0..<3 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(page) * 3.0) { [weak self] in
                    self?.welcome.snapshot(to: "\(dir)/welcome-\(page + 1).png")
                }
                if page < 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.2 + Double(page) * 3.0) { [weak self] in self?.welcome.pressDefault() }
                }
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot-welcome"), i + 1 < CommandLine.arguments.count {
            let path = CommandLine.arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.welcome.snapshot(to: path) }
        }
        runTestHooks()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkStrays(); self?.refreshMenu() }
        refreshTimer?.tolerance = 0.3
        refreshMenu()
        if ProcessInfo.processInfo.environment["SHAREMASK_DUMP_WINDOWS"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.dumpWindows() }
        }
    }

    /// Quit guard: ⌘Q / menu Quit / AppleScript quit need authentication while App lock is on.
    /// Shutdown, restart and logout are never blocked.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard locker.isActive, locker.config.guardQuit, !quitAllowed else { return .terminateNow }
        Log.info("quit requested while App lock is on: asking for authentication")
        // Cancel now and quit again after authenticating. (.terminateLater runs the main thread in a
        // modal mode where queued work, timers and notifications stall — including App lock's own
        // enforcement and the Touch ID callback.)
        locker.card.show(subject: "quit", title: "Quit sharemask?", detail: "Locked apps stay unprotected until sharemask runs again.",
                         icon: NSImage(named: NSImage.applicationIconName)) { [weak self] ok in
            guard ok else { return }
            self?.quitAllowed = true
            NSApp.terminate(nil)
        }
        return .terminateCancel
    }

    /// SIGTERM/SIGINT. With App lock + keep-alive on, exit non-zero after cleanup so the agent
    /// relaunches sharemask (a `pkill` must not be a way around the lock); otherwise a normal quit.
    func handleTerminationSignal() {
        if locker.isActive && locker.config.keepAlive && KeepAlive.runningUnderAgent && !quitAllowed {
            Log.warn("terminated by signal while App lock is on: cleaning up; the keep-alive agent will relaunch")
            meetings?.stop()
            pipeline?.stop()
            exit(75)
        }
        if locker.isActive && locker.config.guardQuit && !quitAllowed {
            NSApp.terminate(nil)   // goes through the quit guard
        } else {
            quitAllowed = true
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        meetings?.stop()
        hotkeys.unregisterAll()
        pipeline?.stop()          // also removes the proxy display if it exists
    }

    // MARK: Config

    private func applyConfig(_ cfg: PresetConfig) {
        pipeline?.config = cfg
        let mode = Pipeline.CaptureMode(rawValue: cfg.captureMode) ?? .ask
        pipeline?.captureMode = mode
        meetings?.mode = mode
        meetings?.calendarLookahead = cfg.calendarLookahead
        hotkeys.set(.panic, combo: cfg.hotkeys.panic) { [weak self] in DispatchQueue.main.async { self?.togglePanic() } }
        hotkeys.set(.toggle, combo: cfg.hotkeys.toggle) { [weak self] in DispatchQueue.main.async { self?.toggleRegions() } }
        hotkeys.set(.pick, combo: cfg.hotkeys.pick) { [weak self] in DispatchQueue.main.async { self?.pickRegion() } }
        hotkeys.set(.reveal, combo: cfg.hotkeys.reveal,
                    handler: { [weak self] in DispatchQueue.main.async { self?.setReveal(true) } },
                    onRelease: { [weak self] in DispatchQueue.main.async { self?.setReveal(false) } })
        hotkeys.set(.allowlist, combo: cfg.hotkeys.allowlist) { [weak self] in DispatchQueue.main.async { self?.toggleAllowlist() } }
        hotkeys.set(.lockAll, combo: cfg.hotkeys.lockAll) { [weak self] in DispatchQueue.main.async { Log.info("hotkey: lock all"); self?.locker.lockAll(reason: "hotkey") } }
        hotkeys.set(.lockApp, combo: cfg.hotkeys.lockApp) { [weak self] in DispatchQueue.main.async { Log.info("hotkey: lock this app"); self?.locker.lockFrontmost() } }
        hotkeys.set(.endShare, combo: cfg.hotkeys.endShare) { [weak self] in DispatchQueue.main.async { self?.endShare(confirm: false) } }
        pointerGuardEnabled = cfg.pointerGuard
        hudEnabled = cfg.hud
        updatePointerGuard()
        updateHUD()
        refreshMenu()
    }

    // MARK: Actions

    private func toggleProxy() {
        guard let p = pipeline else { return }
        // While presenting to a TV, capture is held on by the output mode itself; "Stop" must end
        // the presentation (it used to leave it running).
        if p.output != .proxy { stopPresenting(); return }
        if p.captureMode == .ask || p.captureMode == .auto {
            // Start/Stop means "capture now" / "stop capturing"; the proxy display itself stays.
            if p.state.isRunning || p.state == .starting { meetings?.userStoppedManually() }
            else if p.state == .waitingForWatcher { meetings?.userStartedManually() }
            else { p.start(); meetings?.userStartedManually() }
        } else {
            if p.state.isRunning || p.state == .starting || p.state == .waitingForWatcher { p.stop() } else { p.start() }
        }
        updateHUD()
    }

    private func togglePanic() {
        guard let p = pipeline else { return }
        p.panic.toggle()           // read by the processor on the next frame; no debounce
        Log.info("panic \(p.panic ? "ON" : "off")")
        refreshMenu()
        updateHUD()
    }

    private func toggleRegions() {
        guard let p = pipeline else { return }
        p.regionsEnabled.toggle()
        Log.info("regions \(p.regionsEnabled ? "enabled" : "disabled")")
        refreshMenu()
        updateHUD()
    }

    private func pickRegion() {
        let front = NSWorkspace.shared.frontmostApplication
        pickRegion(pid: front?.processIdentifier ?? 0, bundleID: front?.bundleIdentifier ?? "")
    }

    private func pickRegion(pid: pid_t, bundleID: String) {
        guard picker == nil else { picker?.bringToFront(); return }
        // The editor draws over the app's window, and a locked app is kept hidden: unlock first,
        // then wait for its window to be back before opening the editor.
        if locker.isLocked(bundleID), let app = NSRunningApplication(processIdentifier: pid) {
            Log.info("picker: \(bundleID) is locked — asking to unlock before editing")
            locker.promptUnlock(app, detail: "Unlock to edit what sharemask blurs in it.") { [weak self] in
                self?.ensureWindow(app) { self?.pickRegion(pid: pid, bundleID: bundleID) }
            }
            return
        }
        // Running but with no window open (closed with the red button): ask it to open one, like a
        // Dock click — activating alone doesn't.
        if let app = NSRunningApplication(processIdentifier: pid), locker.windowCountFor(app) == 0, !pickerReopenTried {
            pickerReopenTried = true
            Log.info("picker: \(bundleID) has no open window — asking it to open one")
            ensureWindow(app) { [weak self] in self?.pickRegion(pid: pid, bundleID: bundleID) }
            return
        }
        pickerReopenTried = false
        let picker = RegionPicker(bundleID: bundleID, pid: pid,
                                  existing: config.config.apps[bundleID]?.regions ?? [])
        picker.onSave = { [weak self] bundleID, regions in
            guard let self = self else { return }
            do {
                try self.config.addRegions(bundleID: bundleID, regions: regions, replace: true)
                Log.info("saved \(regions.count) region(s) for \(bundleID)")
            } catch {
                self.alert("Could not save presets.json", "\(error)")
            }
        }
        picker.onClose = { [weak self] in self?.picker = nil }
        self.picker = picker
        picker.begin()
    }

    // MARK: Masks / reveal / allowlist / end share / preview

    /// Reveal, one layer at a time: on an app under a whole-window blur (App lock, or not on the
    /// allowlist in allowlist mode) it lifts just that blur and the drawn regions stay masked; on any
    /// other app it shows the drawn regions too. `all` (⌃⌥⇧R) always shows the app completely.
    ///
    /// Two sources: ⌃⌥R toggles apps on/off (kept until the share ends, across app switches), and a
    /// held key (⌃⌥⇧R, or the remappable global reveal key) shows the front app while held.
    private var revealToggled: Set<String> = []
    private var revealHeld: (bundleID: String, all: Bool)?
    private let revealNote = PromptPanel()

    private func panicBlocksReveal() -> Bool {
        guard pipeline?.panic == true else { return false }
        // Panic deliberately wins over everything; say so instead of silently doing nothing.
        Log.info("reveal ignored: panic is on")
        alerts.show(title: "Panic is on", detail: "Everything stays blurred. Press ⌃⌥B to turn panic off, then reveal again.",
                    primary: "OK", secondary: "Turn panic off", timeout: 4,
                    onPrimary: {}, onSecondary: { [weak self] in self?.togglePanic() })
        return true
    }

    private func isBlanketed(_ bundleID: String) -> Bool {
        effectiveOptions.forceMasked.contains(bundleID)
            || (options.allowlistMode && !config.config.allowlist.contains(bundleID))
            || (showOnlyApp != nil && showOnlyApp != bundleID)
    }

    /// Hold-to-reveal (press/release).
    private func setReveal(_ on: Bool, all: Bool = false) {
        if on {
            guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, !panicBlocksReveal() else { return }
            revealHeld = (front, all)
            Log.info("reveal held for \(front)\(all ? " (everything)" : "")")
        } else {
            guard revealHeld != nil else { return }
            revealHeld = nil
            Log.info("reveal hold released")
        }
        applyReveal()
    }

    /// ⌃⌥R: reveal the front app, or hide it again if it's already revealed.
    private func toggleReveal(for bundleID: String? = nil) {
        guard let front = bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return }
        if revealToggled.contains(front) {
            revealToggled.remove(front)
            Log.info("reveal toggle off for \(front)")
        } else {
            guard !panicBlocksReveal() else { return }
            revealToggled.insert(front)
            Log.info("reveal toggle on for \(front)\(isBlanketed(front) ? ": whole-window blur lifted, drawn regions stay" : "")")
        }
        applyReveal()
    }

    /// End of the share: everything hidden again.
    private func clearReveal() {
        guard !revealToggled.isEmpty || revealHeld != nil else { return }
        revealToggled.removeAll(); revealHeld = nil
        Log.info("reveal off (share ended)")
        applyReveal()
    }

    private func applyReveal() {
        var peeked = Set<String>(), revealed = Set<String>()
        for b in revealToggled { if isBlanketed(b) { peeked.insert(b) } else { revealed.insert(b) } }
        if let h = revealHeld {
            if h.all || !isBlanketed(h.bundleID) { revealed.insert(h.bundleID); peeked.remove(h.bundleID) } else { peeked.insert(h.bundleID) }
        }
        if options.peeked != peeked || options.revealed != revealed {
            options.peeked = peeked
            options.revealed = revealed
        }
        // A note on the real screen (never shared) while anything is toggled on.
        if revealToggled.isEmpty { revealNote.dismiss(); return }
        let names = revealToggled.sorted().map { b in NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName ?? b }
        let partial = revealToggled.contains { isBlanketed($0) }
        revealNote.show(title: "Revealing \(names.joined(separator: ", "))",
                        detail: (partial ? "Drawn masks stay on. " : "") + "⌃⌥R in the app hides it again; everything hides when the share ends.",
                        primary: "", secondary: "", timeout: 6 * 3600, topOffset: 12, icon: "eye", on: pipeline?.source.id,
                        onPrimary: {}, onSecondary: {})
    }

    private func toggleMask(_ key: String) {
        if options.disabled.contains(key) { options.disabled.remove(key) } else { options.disabled.insert(key) }
        Log.info("mask \(key) \(options.disabled.contains(key) ? "disabled" : "enabled")")
    }

    private func toggleAllowlist() {
        options.allowlistMode.toggle()
        Log.info("allowlist mode \(options.allowlistMode ? "ON" : "off") (\(config.config.allowlist))")
        if options.allowlistMode && config.config.allowlist.isEmpty {
            alerts.show(title: "Allowlist mode is on, but the allowlist is empty", detail: "Everything is masked. Add bundle IDs to \"allowlist\" in presets.json (e.g. com.apple.Keynote).",
                        primary: "OK", secondary: "Open presets", timeout: 15, onPrimary: {}, onSecondary: { NSWorkspace.shared.open(ConfigStore.fileURL) })
        }
    }

    func setShowOnly(_ b: String?) {
        guard b != showOnlyApp else { return }
        showOnlyApp = b
        Log.info("show only: \(b ?? "entire screen") (rest hidden with \(hiddenStyle))")
    }

    func setHiddenStyle(_ s: String) {
        guard s != hiddenStyle else { return }
        hiddenStyle = s
        Log.info("hidden areas: \(s)")
    }

    private func togglePreview() {
        guard let p = pipeline else { return }
        preview.onNeedsFrame = { [weak p] in p?.requestRerender() }
        preview.onShowOnly = { [weak self] b in self?.setShowOnly(b) }
        preview.onHiddenStyle = { [weak self] s in self?.setHiddenStyle(s) }
        preview.sync(showOnly: showOnlyApp, hiddenStyle: hiddenStyle)
        preview.toggle(sourceDisplayID: p.source.id, device: p.metalDevice, context: p.redactor.context)
        p.mirror = preview.isVisible ? preview : nil
        if preview.isVisible && !p.state.isRunning { preview.setStatus("Not capturing: press Start to see the masked screen") }
        refreshMenu()
    }

    private func endShare(confirm: Bool) {
        guard let p = pipeline else { return }
        let go = { [weak self] in
            let wasPresenting = p.output != .proxy
            self?.meetings?.userStoppedManually()   // don't re-prompt for the same meeting
            p.endShare()
            // Back in standby: capture starts again on the next meeting prompt or "Start capturing".
            self?.alerts.show(title: wasPresenting ? "Presenting stopped" : "Share ended — sharemask is in standby",
                              detail: wasPresenting ? "The TV no longer shows anything from sharemask."
                                                    : "The “sharemask” display was removed, so your call app stopped sharing it. Start capturing again any time from the menu.",
                              primary: "OK", secondary: "Start again", timeout: 10,
                              onPrimary: {}, onSecondary: { self?.toggleProxy() })
            self?.refreshMenu()
        }
        if confirm {
            alerts.show(title: "End the share now?", detail: "This removes the “sharemask” display, which ends the share in your call app.",
                        primary: "End share", secondary: "Cancel", timeout: 30, onPrimary: go, onSecondary: {})
        } else { go() }
    }

    private func stallAlert(_ message: String) {
        Log.error("ALERT: \(message)")
        menuBar.setIcon(.error)
        alerts.show(title: "sharemask: capture stalled", detail: message + ". Viewers see black until frames resume. End the share if it doesn't recover.",
                    primary: "End share now", secondary: "Keep going", timeout: 30,
                    onPrimary: { [weak self] in self?.endShare(confirm: false) }, onSecondary: {})
    }

    /// Login item via SMAppService (macOS 13+). Registers THIS bundle's path, so do it from the
    /// installed copy (/Applications), not from build/.
    private var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    private func toggleLoginItem() {
        do {
            if launchAtLogin { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            Log.info("launch at login \(launchAtLogin ? "enabled" : "disabled") for \(Bundle.main.bundlePath)")
        } catch {
            alert("Could not change login item", "\(error.localizedDescription)\n\nmacOS may require approval under System Settings → General → Login Items.")
        }
        refreshMenu()
    }

    private func changeHotkey(_ name: String) {
        let hk = config.config.hotkeys
        let current: String? = ["panic": hk.panic, "toggle": hk.toggle, "pick": hk.pick, "reveal": hk.reveal,
                                "allowlist": hk.allowlist, "endShare": hk.endShare,
                                "lockAll": hk.lockAll, "lockApp": hk.lockApp][name] ?? nil
        let title = MenuBar.hotkeyNames.first { $0.0 == name }?.1 ?? name
        recorder.record(actionName: title, current: current) { [weak self] combo in
            guard let self = self, let combo = combo else { return }
            do {
                try self.config.setHotkey(name, combo: combo)
                Log.info("hotkey \(name) → '\(combo)'")
            } catch { self.alert("Could not save presets.json", "\(error)") }
        }
    }

    private func dumpWindows() {
        var cache: [pid_t: String?] = [:]
        let list = WindowTracker.copyOnScreenWindows(bundleCache: &cache)
        Log.info("window dump (\(list.count) windows, front to back):")
        for w in list {
            let b = w.boundsPoints
            Log.info("  win \(w.windowID) pid=\(w.pid) \(w.bundleID ?? "?") layer=\(w.layer) alpha=\(w.alpha) sharing=\(w.sharingState) bounds=(\(Int(b.minX)),\(Int(b.minY)) \(Int(b.width))x\(Int(b.height))) title=\(w.title ?? "")")
        }
        NSWorkspace.shared.activateFileViewerSelecting([Log.fileURL])
    }

    private func masksEntries() -> [MenuBar.MaskEntry] {
        var out: [MenuBar.MaskEntry] = []
        let cfg = config.config
        for (n, (bundleID, app)) in cfg.apps.sorted(by: { $0.key < $1.key }).enumerated() {
            let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName ?? bundleID
            let shortcut = n < 9 ? "   ⌃⌥\(n + 1)" : ""
            out.append(.init(title: "\(n + 1). \(name)\(shortcut)", key: bundleID, enabled: !options.disabled.contains(bundleID)))
            for r in app.regions {
                let key = "\(bundleID)/\(r.name)"
                out.append(.init(title: r.name, key: key, enabled: !options.disabled.contains(key) && !options.disabled.contains(bundleID)))
            }
        }
        for rule in cfg.rules {
            out.append(.init(title: "Rule: \(rule.name)", key: "rule:\(rule.name)", enabled: !options.disabled.contains("rule:\(rule.name)")))
        }
        if cfg.maskNotifications {
            out.append(.init(title: "Notification banners", key: RegionResolver.notificationCenterBundleID,
                             enabled: !options.disabled.contains(RegionResolver.notificationCenterBundleID)))
        }
        return out
    }

    private func togglePointerGuard() { pointerGuardEnabled.toggle(); updatePointerGuard(); refreshMenu() }
    private func toggleHUD() { hudEnabled.toggle(); updateHUD(); refreshMenu() }

    private func updatePointerGuard() {
        guard let g = pointerGuard else { return }
        pointerGuardEnabled ? g.enable() : g.disable()
    }

    private func updateHUD() {
        guard hudEnabled, let p = pipeline else { hud.hide(); return }
        hud.show(on: pipeline?.source.id ?? launch.source.id)
        if p.panic { hud.set(.panic) }
        else if !p.state.isRunning { hud.set(.stopped) }
        else if !p.regionsEnabled { hud.set(.regionsOff) }
        else { hud.set(.safe) }
    }

    /// Running GUI apps (for "Pick regions for app") and apps present in presets.json.
    private func refreshAppMenus() {
        let me = Bundle.main.bundleIdentifier
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != me && !$0.isTerminated }
            .map { MenuBar.RunningApp(name: $0.localizedName ?? $0.bundleIdentifier!, pid: $0.processIdentifier, bundleID: $0.bundleIdentifier!) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let configured = config.config.apps.map { (bundleID, app) -> MenuBar.ConfiguredApp in
            let proc = running.first { $0.bundleID == bundleID }
            let name = proc?.name ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleName"] as? String } ?? bundleID
            return MenuBar.ConfiguredApp(name: name, bundleID: bundleID, regionCount: app.regions.count, pid: proc?.pid)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        menuBar.updateApps(running: running, configured: configured)
        menuBar.updateMasks(masksEntries(), revealHotkey: config.config.hotkeys.reveal)
        menuBar.updateHotkeys(config.config.hotkeys)
    }

    // MARK: Menu refresh

    private func refreshMenu() {
        guard let menuBar = menuBar else { return }
        var status = "Proxy display: not created"
        var latency = ""
        var warning: String? = config.lastError
        var running = false, panic = false, regions = true
        permissionMissing = false

        if let err = launch.error {
            status = "Error"
            warning = err
            menuBar.setIcon(.error)
        } else if let p = pipeline {
            running = p.state.isRunning
            panic = p.panic
            regions = p.regionsEnabled
            let out = p.presenter?.outputPixelSize ?? .zero
            switch p.state {
            case .idle, .stopped: status = "Stopped — no proxy display"; menuBar.setIcon(.idle)
            case .starting: status = "Starting proxy display…"; menuBar.setIcon(.idle)
            case .waitingForWatcher: status = "Standby — \(meetings?.statusText ?? "no meeting")"; menuBar.setIcon(.idle)
            case .running:
                status = "Ready — share the “sharemask” display (\(Int(out.width))×\(Int(out.height)))"
                menuBar.setIcon(panic ? .panic : .active)
                latency = "Latency: \(p.clock.summary())"
            case .error(let e):
                status = "Error"; warning = e; menuBar.setIcon(.error)
                permissionMissing = e.contains("permission")
            }
            if !vdSafe(p) {
                warning = (warning.map { $0 + " · " } ?? "") + "virtual display is main or mirrored — un-mirror it in System Settings → Displays"
                menuBar.setIcon(.error)
            }
            if p.virtualDisplayModeChanged {
                warning = (warning.map { $0 + " · " } ?? "") + "virtual display mode was changed; teardown requires relaunch"
            }
            if p.panic && p.state.isRunning { status = "PANIC — whole feed redacted" }
            if options.allowlistMode && p.state.isRunning { status += " · ALLOWLIST" }
            if let b = showOnlyApp, p.state.isRunning {
                status += " · only \(NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName ?? b)"
            }
            if !options.revealed.isEmpty { status += " · REVEALING \(options.revealed.joined(separator: ","))" }
            if !options.peeked.isEmpty { status += " · PEEKING \(options.peeked.joined(separator: ","))" }
            if p.state.isRunning, let m = meetings { latency += "\n" + m.statusText }
        }

        // The window's data and the submenus are only rebuilt when someone can see them (menu being
        // opened, window visible); the once-a-second timer otherwise only updates icon + status.
        updateNotificationWatcherNeed()
        if mainWindow.isVisible { updateModel() }
        if menuNeedsFullRefresh {
            menuNeedsFullRefresh = false
            menuBar.updateAppLock(appLockModel())
            menuBar.updatePresent(AppDelegate.externalScreens(), active: pipeline?.output ?? .proxy)
            menuBar.updateScreens(AppDelegate.shareableScreens(), selected: pipeline?.source.id ?? CGMainDisplayID())
            menuBar.updateVersion(current: UpdateChecker.currentVersion, status: updates.status,
                                  checksEnabled: updates.enabled, homebrew: UpdateChecker.installedWithHomebrew)
        }
        menuBar.update(status: status, latency: latency, warning: warning, running: running, panic: panic,
                       regionsEnabled: regions, pointerGuard: pointerGuardEnabled, hud: hudEnabled,
                       hotkeys: config.config.hotkeys, needsPermission: permissionMissing,
                       needsRelaunch: pipeline?.needsRelaunch ?? false, allowlistMode: options.allowlistMode,
                       previewShown: preview.isVisible, launchAtLogin: launchAtLogin,
                       strayCount: strayCount, displayExists: pipeline?.virtualDisplay != nil)
    }

    /// Quit and start a fresh instance (needed after Screen Recording is granted to a running app).
    private func relaunch() {
        quitAllowed = true
        let url = Bundle.main.bundleURL
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open -n \"\(url.path)\""]
        try? task.run()
        NSApp.terminate(nil)
    }

    private func vdSafe(_ p: Pipeline) -> Bool { p.virtualDisplay?.isSafeToPresent ?? true }

    private var pickerReopenTried = false

    /// Makes sure the app has a window: if it has none, sends the same "reopen" a Dock click sends,
    /// then waits (≤ 3 s) for the window before calling `then`.
    private func ensureWindow(_ app: NSRunningApplication, then: @escaping () -> Void) {
        if locker.windowCountFor(app) == 0, let url = app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
                if let err = err { Log.warn("picker: reopen failed: \(err.localizedDescription)") }
            }
        }
        waitForWindow(app, attempts: 30, then: then)
    }

    /// Calls `then` once the app has a window (checks every 0.1 s, gives up after `attempts`).
    private func waitForWindow(_ app: NSRunningApplication, attempts: Int, then: @escaping () -> Void) {
        if locker.windowCountFor(app) > 0 || attempts <= 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: then)   // let it finish appearing
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.waitForWindow(app, attempts: attempts - 1, then: then) }
    }

    /// Standard menu bar for while the sharemask window is open (the app is a regular app then).
    /// Without it ⌘W, ⌘Q, ⌘M and copy/paste do nothing, because those come from the main menu.
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        func sub(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            it.submenu = m
            main.addItem(it)
        }
        func item(_ t: String, _ a: Selector?, _ k: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            return i
        }
        sub("sharemask", [
            item("About sharemask", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""),
            .separator(),
            item("Hide sharemask", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            item("Quit sharemask", #selector(NSApplication.terminate(_:)), "q"),
        ])
        sub("File", [item("Close Window", #selector(NSWindow.performClose(_:)), "w")])
        sub("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        sub("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:)), ""),
        ])
        return main
    }

    // MARK: Windows (main + onboarding)

    private func updateNowGuarded() {
        locker.authorize("settings", title: "Update sharemask", detail: "sharemask will quit and relaunch.") { [weak self] in
            self?.quitAllowed = true
            self?.updates.updateNow()
        }
    }

    private func wireModelActions() {
        var a = AppModel.Actions()
        a.toggleCapture = { [weak self] in self?.toggleProxy() }
        a.panic = { [weak self] in self?.togglePanic() }
        a.toggleRegions = { [weak self] in self?.toggleRegions() }
        a.toggleMask = { [weak self] b in self?.toggleMask(b) }
        a.editRegions = { [weak self] b in
            guard let self = self else { return }
            let pid = NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.processIdentifier ?? 0
            if pid == 0 {
                let n = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b).flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleName"] as? String } ?? b
                self.alert("Open \(n) first", "The region editor draws on top of the app's window, so the app needs to be open.")
                return
            }
            NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.pickRegion(pid: pid, bundleID: b) }
        }
        a.toggleLock = { [weak self] in self?.appLockCommand("toggle", nil) }
        a.toggleLockApp = { [weak self] b in self?.appLockCommand("app", b) }
        a.setCloseDelay = { [weak self] v in self?.appLockCommand("closeRelock", "\(v)") }
        a.setLockPassword = { [weak self] in self?.appLockCommand("password", nil) }
        a.removeLockPassword = { [weak self] in self?.appLockCommand("removePassword", nil) }
        a.retryLockSettings = { [weak self] in self?.locker.retryLoad(); self?.updateModel() }
        a.lockNow = { [weak self] b in self?.locker.lockNow(b) }
        a.toggleHideNotifications = { [weak self] in self?.appLockCommand("hideNotifs", nil) }
        a.setAppLockSetting = { [weak self] b, key, v in self?.appLockCommand("appSetting", "\(b)|\(key)|\(v)") }
        a.stopLocking = { [weak self] b in self?.appLockCommand("app", b) }
        a.chooseAppToLock = { [weak self] in
            let panel = NSOpenPanel()
            panel.title = "Choose an app to lock"
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.allowedContentTypes = [.application]
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = true
            NSApp.activate(ignoringOtherApps: true)
            guard panel.runModal() == .OK else { return }
            for url in panel.urls {
                guard let b = Bundle(url: url)?.bundleIdentifier else { continue }
                if !(self?.locker.config.apps.contains(b) ?? true) { self?.appLockCommand("app", b) }
            }
        }
        a.present = { [weak self] tv, mirror in self?.present(tv: tv, mirror: mirror) }
        a.stopPresenting = { [weak self] in self?.stopPresenting() }
        a.askScreen = { _ = CGRequestScreenCaptureAccess() }
        a.askAX = { WindowEvacuator.requestTrust() }
        a.preview = { [weak self] in self?.togglePreview() }
        a.setShowOnly = { [weak self] b in self?.setShowOnly(b); self?.updateModel() }
        a.setHiddenStyle = { [weak self] s in self?.setHiddenStyle(s); self?.updateModel() }
        a.shortcuts = { [weak self] in self?.keysPanel.show(on: self?.launch.source.id ?? CGMainDisplayID()) }
        a.update = { [weak self] in self?.updateNowGuarded() }
        a.openMenu = { [weak self] in self?.menuBar.openMenu() }
        model.actions = a
    }

    /// Copies current state into the SwiftUI model (called from refreshMenu, i.e. ≥ once a second).
    private func updateModel() {
        guard let p = pipeline else { return }
        let m = model
        let phase: AppModel.Phase
        var title: String, subtitle: String
        switch p.state {
        case .running where p.panic: phase = .panic; title = "Panic"; subtitle = "Everything you share is pixellated. Press Restore or ⌃⌥B."
        case .running where p.output != .proxy:
            phase = .presenting; title = "Presenting"
            subtitle = "Masks are applied on \(AppDelegate.externalScreens().first { $0.id == p.output.tv }?.name ?? "the TV")."
        case .running:
            phase = .live; title = "Live"; subtitle = "In your call, share the screen called “sharemask”."
            if let id = p.guardedDisplayID, let n = SharePickerAssist.listedNumber(of: id) {
                subtitle = "In your call, share the screen called “sharemask” (lists that number screens show it as “Screen \(n)”)."
            }
        case .starting: phase = .starting; title = "Starting…"; subtitle = "Creating the sharemask display."
        case .error(let e): phase = .error; title = "Needs attention"; subtitle = e
        default:
            phase = .standby; title = "Standby"
            let s = meetings?.statusText ?? ""
            subtitle = s.hasPrefix("no meeting") || s.isEmpty ? "sharemask starts when a call begins, or press Start." : s.capitalizedFirst
        }
        if m.phase != phase { m.phase = phase }
        if m.title != title { m.title = title }
        if m.subtitle != subtitle { m.subtitle = subtitle }
        let lat = phase == .live || phase == .presenting || phase == .panic
            ? String(format: "%.0f fps · %.0f ms", p.clock.summary().fps, p.clock.summary().captureToPresentP95) : ""
        if m.latency != lat { m.latency = lat }
        if m.regionsOn != p.regionsEnabled { m.regionsOn = p.regionsEnabled }

        func name(_ b: String) -> String {
            NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: b).flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleName"] as? String } ?? b
        }
        let masks = config.config.apps.keys.sorted().map { b -> AppModel.AppItem in
            let n = config.config.apps[b]?.regions.count ?? 0
            return .init(id: b, name: name(b), on: !options.disabled.contains(b), detail: "\(n) region\(n == 1 ? "" : "s")")
        }
        if m.maskApps != masks { m.maskApps = masks }
        let lm = appLockModel()
        if m.lockOn != lm.enabled { m.lockOn = lm.enabled }
        if m.lockCloseDelay != locker.config.closeDelay { m.lockCloseDelay = locker.config.closeDelay }
        if m.lockHidesNotifications != locker.config.hidesNotifications { m.lockHidesNotifications = locker.config.hidesNotifications }
        if m.lockHasPassword != locker.config.hasPassword { m.lockHasPassword = locker.config.hasPassword }
        if m.lockSettingsUnreadable != locker.settingsUnreadable { m.lockSettingsUnreadable = locker.settingsUnreadable }
        let cfg = locker.config
        let locks = lm.apps.map { a -> AppModel.AppItem in
            var item = AppModel.AppItem(id: a.bundleID, name: a.name, on: a.locked, detail: a.unlockedNow ? "unlocked" : "")
            item.closeDelay = cfg.closeDelay(for: a.bundleID)
            item.relockMinutes = cfg.relockMinutes(for: a.bundleID)
            item.hidesNotifications = cfg.hidesNotifications(for: a.bundleID)
            return item
        }
        if m.lockApps != locks { m.lockApps = locks }
        let screens = AppDelegate.externalScreens().map { AppModel.Screen(id: $0.id, name: $0.name) }
        if m.screens != screens { m.screens = screens }
        let tv = p.output.tv
        if m.presentingTo != tv { m.presentingTo = tv }
        var mirror = false
        if case .mirror = p.output { mirror = true }
        if m.presentingMirror != mirror { m.presentingMirror = mirror }
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .map { AppModel.AppItem(id: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!, on: false, detail: "") }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        if m.runningApps != running { m.runningApps = running }
        if m.showOnly != showOnlyApp { m.showOnly = showOnlyApp }
        if m.hiddenStyle != hiddenStyle { m.hiddenStyle = hiddenStyle }
        let ver = UpdateChecker.currentVersion
        if m.version != ver { m.version = ver }
        var upd: String?
        if case .available(let v) = updates.status { upd = v }
        if m.updateAvailable != upd { m.updateAvailable = upd }
        if CommandLine.arguments.contains("--demo-model") { applyDemoModel(); return }   // README screenshots
        if m.keys.isEmpty {
            m.keys = [("⌃⌥B", "panic"), ("⌃⌥R", "reveal on/off"), ("⌃⌥M", "masks on/off"), ("⌃⇧⌘L", "lock apps")]
        }
    }

    /// Made-up content for the README screenshot (never shown in normal use).
    private func applyDemoModel() {
        let m = model
        m.phase = .live; m.title = "Live"; m.subtitle = "In your call, share the screen called “sharemask”."
        m.latency = "60 fps · 6 ms"; m.regionsOn = true
        m.maskApps = [.init(id: "net.whatsapp.WhatsApp", name: "WhatsApp", on: true, detail: "2 regions"),
                      .init(id: "com.tinyspeck.slackmacgap", name: "Slack", on: true, detail: "1 region"),
                      .init(id: "com.apple.MobileSMS", name: "Messages", on: true, detail: "1 region")]
        m.lockOn = true
        m.lockApps = [.init(id: "com.apple.Photos", name: "Photos", on: true, detail: ""),
                      .init(id: "com.apple.Notes", name: "Notes", on: true, detail: "unlocked"),
                      .init(id: "com.apple.MobileSMS", name: "Messages", on: true, detail: "")]
        m.screens = [.init(id: 99, name: "Living Room TV (AirPlay)")]
        m.presentingTo = nil
        m.version = UpdateChecker.currentVersion
        m.keys = [("⌃⌥B", "panic"), ("⌃⌥R", "reveal on/off"), ("⌃⌥M", "masks on/off"), ("⌃⇧⌘L", "lock apps")]
    }

    /// Opened by the user (Finder, Launchpad, Dock) → show the window. Not at login, not when
    /// relaunched by the keep-alive agent after a force-quit, not in tests.
    private var launchedByUser: Bool {
        if FileManager.default.fileExists(atPath: AppDelegate.showWindowMarker.path) {
            try? FileManager.default.removeItem(at: AppDelegate.showWindowMarker)
            return true
        }
        if KeepAlive.runningUnderAgent || CommandLine.arguments.contains("--script") || CommandLine.arguments.contains("--no-handover") { return false }
        let ev = NSAppleEventManager.shared().currentAppleEvent
        let loginItem = ev?.eventID == kAEOpenApplication && ev?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        return !loginItem
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindow.show()
        return true
    }

    // MARK: App lock

    private func syncLockState() {
        pipeline?.options = effectiveOptions
        syncNotificationCovers()
        refreshMenu()
    }

    /// Which banners to cover on the user's own screen: those of apps that are locked right now,
    /// matched by the app name Notification Center shows. Off unless App lock ▸ Hide notification previews.
    private func syncNotificationCovers() {
        guard locker.isActive, locker.config.anyHidesNotifications else { notifications.coverApps = [:]; return }
        var map: [String: String] = [:]
        for b in locker.config.apps where locker.isLocked(b) && locker.config.hidesNotifications(for: b) {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: b).first?.localizedName
            let bundleName = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b).flatMap { Bundle(url: $0) }
            for n in [running, bundleName?.infoDictionary?["CFBundleDisplayName"] as? String, bundleName?.infoDictionary?["CFBundleName"] as? String].compactMap({ $0 }) {
                map[n] = b
            }
        }
        notifications.coverApps = map
    }

    /// If App lock wants the keep-alive agent and this instance wasn't started by it, start the
    /// agent's instance and exit (the new one waits for us to go). Returns true when exiting.
    private func handOverToKeepAliveIfNeeded() -> Bool {
        // Test runs (--no-handover / test Keychain entry) must never install OR remove the user's agent.
        if CommandLine.arguments.contains("--no-handover") || CommandLine.arguments.contains("--lock-test-store")
            || ProcessInfo.processInfo.environment["SHAREMASK_LOCK_TEST_STORE"] != nil { return false }
        let want = locker.isActive && locker.config.keepAlive
        let exe = Bundle.main.executablePath
        if want && !KeepAlive.runningUnderAgent {
            if KeepAlive.installedExecutable != exe || !KeepAlive.isLoaded { KeepAlive.install() } else { KeepAlive.kickstart() }
            Log.info("handing over to the keep-alive agent")
            if launchedByUserAtStart { FileManager.default.createFile(atPath: AppDelegate.showWindowMarker.path, contents: nil) }
            quitAllowed = true
            DispatchQueue.main.async { exit(0) }
            return true
        }
        if !want && FileManager.default.fileExists(atPath: KeepAlive.plistURL.path) {
            KeepAlive.uninstall(reopen: KeepAlive.runningUnderAgent)
            if KeepAlive.runningUnderAgent { quitAllowed = true; DispatchQueue.main.async { exit(0) }; return true }
        }
        return false
    }

    private func appLockModel() -> MenuBar.AppLockModel {
        let c = locker.config
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && !AppLocker.unlockable.contains($0.bundleIdentifier!) }
        var ids = c.apps
        for r in running where !ids.contains(r.bundleIdentifier!) { ids.append(r.bundleIdentifier!) }
        let unlockedNow = Set(locker.unlockedApps)
        let apps = ids.map { b -> (bundleID: String, name: String, locked: Bool, unlockedNow: Bool) in
            let name = running.first { $0.bundleIdentifier == b }?.localizedName
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: b).flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleName"] as? String } ?? b
            return (b, name, c.apps.contains(b), unlockedNow.contains(b))
        }.sorted { ($0.locked ? 0 : 1, $0.name.lowercased()) < ($1.locked ? 0 : 1, $1.name.lowercased()) }
        return .init(enabled: c.enabled, apps: apps, relockMinutes: c.relockMinutes, closeDelay: c.closeDelay,
                     hideNotifications: c.hidesNotifications, relockOnSleep: c.relockOnSleep,
                     guardQuit: c.guardQuit, keepAlive: c.keepAlive, hasPassword: c.hasPassword)
    }

    /// Every change except turning App lock ON and "lock all" needs authentication while active.
    private func appLockCommand(_ c: String, _ arg: String?) {
        let change: (@escaping () -> Void) -> Void = { [weak self] action in
            self?.locker.authorize("settings", title: "Change App lock settings", detail: "Confirm it's you.", then: action)
        }
        switch c {
        case "lockAll": locker.lockAll(reason: "menu")
        case "lockApp":
            // Menu clicks make sharemask frontmost; lock the app that was in front before.
            if let prev = previousFrontApp, prev.bundleIdentifier != Bundle.main.bundleIdentifier { prev.activate(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.locker.lockFrontmost() } }
        case "toggle":
            if locker.config.enabled {
                change { [weak self] in self?.locker.update { $0.enabled = false }; self?.afterKeepAliveSettingChange() }
            } else {
                locker.update { $0.enabled = true }
                if locker.config.apps.isEmpty {
                    alerts.show(title: "App lock is on", detail: "Tick the apps to lock under App lock ▸ Apps to lock.",
                                primary: "OK", secondary: "Later", timeout: 8, onPrimary: {}, onSecondary: {})
                }
                afterKeepAliveSettingChange()
            }
        case "app":
            guard let b = arg else { return }
            if locker.config.apps.contains(b) {
                change { [weak self] in self?.locker.update { $0.apps.removeAll { $0 == b }; $0.appSettings?[b] = nil } }
            } else {
                // Adding a lock never needs auth (it only makes things stricter).
                locker.update { $0.apps.append(b); if !$0.enabled { $0.enabled = true } }
                afterKeepAliveSettingChange()
            }
        case "relock":
            let m = Int(arg ?? "5") ?? 5
            if m < locker.config.relockMinutes || !locker.isActive { locker.update { $0.relockMinutes = m } }
            else { change { [weak self] in self?.locker.update { $0.relockMinutes = m } } }
        case "appSetting":
            // "bundle|key|value". Making it stricter never asks; loosening asks for Touch ID.
            let parts = (arg ?? "").split(separator: "|").map(String.init)
            guard parts.count == 3, let v = Int(parts[2]) else { return }
            let b = parts[0], key = parts[1]
            let c = locker.config
            func rank(_ x: Int) -> Int { x < 0 ? Int.max : x }   // never = loosest
            let stricter: Bool
            switch key {
            case "close": stricter = rank(v) <= rank(c.closeDelay(for: b))
            case "background": stricter = v <= c.relockMinutes(for: b)
            case "notifications": stricter = (v != 0) || !c.hidesNotifications(for: b)
            default: return
            }
            let apply = { [weak self] in
                self?.locker.update { cfg in
                    cfg.setAppSettings(b) { a in
                        switch key {
                        case "close": a.closeRelockSeconds = v
                        case "background": a.relockMinutes = v
                        default: a.hideNotifications = v != 0
                        }
                    }
                }
                Log.info("app lock: \(b) \(key) → \(v)")
            }
            if stricter || !locker.isActive { apply() } else { change(apply) }
        case "hideNotifs":
            if !locker.config.hidesNotifications { locker.update { $0.hideNotifications = true } }
            else { change { [weak self] in self?.locker.update { $0.hideNotifications = false } } }
        case "closeRelock":
            let v = Int(arg ?? "0") ?? 0
            let cur = locker.config.closeDelay
            // stricter = locks sooner (never counts as loosest)
            func rank(_ x: Int) -> Int { x < 0 ? Int.max : x }
            if rank(v) <= rank(cur) || !locker.isActive { locker.update { $0.closeRelockSeconds = v } }
            else { change { [weak self] in self?.locker.update { $0.closeRelockSeconds = v } } }
        case "sleep":
            if !locker.config.relockOnSleep { locker.update { $0.relockOnSleep = true } }
            else { change { [weak self] in self?.locker.update { $0.relockOnSleep = false } } }
        case "guardQuit":
            if !locker.config.guardQuit { locker.update { $0.guardQuit = true } }
            else { change { [weak self] in self?.locker.update { $0.guardQuit = false } } }
        case "keepAlive":
            if !locker.config.keepAlive { locker.update { $0.keepAlive = true }; afterKeepAliveSettingChange() }
            else { change { [weak self] in self?.locker.update { $0.keepAlive = false }; self?.afterKeepAliveSettingChange() } }
        case "password": change { [weak self] in self?.askNewPassword() }
        case "removePassword":
            change { [weak self] in
                guard let self = self else { return }
                if !self.locker.setPassword(nil) {
                    self.alert("Password not removed", "macOS didn't allow sharemask to change its Keychain item. Try again and choose Allow when asked.")
                }
                self.updateModel()
            }
        default: break
        }
    }

    /// Saved App lock settings are still in the Keychain (older version) and macOS said no.
    private func offerLockSettingsRetry() {
        guard locker.settingsUnreadable else { return }
        alerts.show(title: "App lock is waiting for Keychain access",
                    detail: "Your settings move out of the Keychain once (after updating). Allow access when macOS asks.",
                    primary: "Try again", secondary: "Later", timeout: 120,
                    onPrimary: { [weak self] in
                        self?.locker.retryLoad()
                        self?.updateModel()
                        if self?.locker.settingsUnreadable == true { self?.offerLockSettingsRetry() }
                    },
                    onSecondary: {})
    }

    private func afterKeepAliveSettingChange() {
        let want = locker.isActive && locker.config.keepAlive
        let installed = FileManager.default.fileExists(atPath: KeepAlive.plistURL.path)
        guard want != installed || (want && !KeepAlive.runningUnderAgent) else { return }
        quitAllowed = true
        _ = handOverToKeepAliveIfNeeded()
        quitAllowed = false
    }

    private func askNewPassword() {
        let a = NSAlert()
        a.messageText = "Set a sharemask password"
        a.informativeText = "Used on lock cards besides Touch ID (your Mac login password keeps working too). At least 4 characters.\n\nIt's kept in your login keychain, so macOS may ask you to allow sharemask access to it, e.g. the first time it's used after an update."
        let f1 = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24)); f1.placeholderString = "New password"
        let f2 = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); f2.placeholderString = "Repeat"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54)); box.addSubview(f1); box.addSubview(f2)
        a.accessoryView = box
        a.addButton(withTitle: "Set"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f1
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard f1.stringValue.count >= 4, f1.stringValue == f2.stringValue else {
            alert("Password not set", "The two entries must match and be at least 4 characters.")
            return
        }
        setLockPassword(f1.stringValue)
    }

    private func setLockPassword(_ pw: String) {
        if !locker.setPassword(pw) {
            alert("Password not set", locker.settingsUnreadable
                  ? "Your App lock settings are still waiting for Keychain access. Press Try again in the App lock card first."
                  : "macOS didn't allow sharemask to save it in your Keychain.")
        }
        updateModel()
    }

    // MARK: Which screen to share

    /// Physical screens (sharemask's own proxy excluded), main first.
    static func realScreens() -> [(id: CGDirectDisplayID, name: String)] {
        let ids = DisplayLayout.realDisplays(excluding: nil).sorted { CGDisplayIsMain($0) > CGDisplayIsMain($1) }
        return ids.map { id in
            let name = NSScreen.screens.first { $0.displayID == id }?.localizedName
                ?? (CGDisplayIsBuiltin(id) != 0 ? "Built-in display" : (CGDisplayIsInMirrorSet(id) != 0 ? "External display (mirroring)" : "External display"))
            return (id, name)
        }
    }

    /// AirPlay receivers show up as screens named "<device> (AirPlay)". They're presentation
    /// targets, never a screen you'd mirror into a call.
    static func isAirPlay(_ id: CGDirectDisplayID) -> Bool {
        (NSScreen.screens.first { $0.displayID == id }?.localizedName ?? "").range(of: "AirPlay", options: .caseInsensitive) != nil
    }
    static var airPlayConnected: Bool { DisplayLayout.realDisplays(excluding: nil).contains(where: isAirPlay) }

    /// Screens offered as "the screen to share": real screens minus AirPlay receivers.
    static func shareableScreens() -> [(id: CGDirectDisplayID, name: String)] {
        realScreens().filter { !isAirPlay($0.id) }
    }

    /// Display IDs change across reconnects; remember the screen by vendor/model/serial.
    private static func screenKey(_ id: CGDirectDisplayID) -> String {
        "\(CGDisplayVendorNumber(id)):\(CGDisplayModelNumber(id)):\(CGDisplaySerialNumber(id))"
    }

    private func savedSource() -> SourceDisplay? {
        guard let key = UserDefaults.standard.string(forKey: "sourceScreen"),
              let id = AppDelegate.shareableScreens().first(where: { AppDelegate.screenKey($0.id) == key })?.id else { return nil }
        return SourceDisplay.current(id: id)
    }

    private func chooseScreen(_ id: CGDirectDisplayID) {
        UserDefaults.standard.set(AppDelegate.screenKey(id), forKey: "sourceScreen")
        pipeline?.setSource(id)
        refreshMenu()
    }

    // MARK: Presenting to a TV / projector (HDMI, AirPlay, Sidecar)

    /// Physical screens other than the built-in one (and other than sharemask's proxy).
    /// Present targets: real screens other than the built-in one. (With the lid closed and only an
    /// external connected there is nothing to present to: that screen is the one being mirrored.)
    static func externalScreens() -> [(id: CGDirectDisplayID, name: String)] {
        let all = realScreens()
        guard all.count > 1 else { return [] }
        return all.filter { CGDisplayIsBuiltin($0.id) == 0 }
    }

    private func present(tv: CGDirectDisplayID, mirror: Bool) {
        guard let p = pipeline else { return }
        UserDefaults.standard.set(mirror ? "mirror" : "extend", forKey: "presentMode")
        Log.info("present to \(tv): \(mirror ? "masked mirror" : "masked extend")")
        p.setOutput(mirror ? .mirror(tv) : .overlay(tv))
        if p.state == .stopped || p.state == .idle { p.start() }
        refreshMenu()
    }

    private func stopPresenting() {
        guard let p = pipeline, p.output != .proxy else { return }
        Log.info("stop presenting")
        p.setOutput(.proxy)
        refreshMenu()
    }

    /// A new external screen appeared → offer to present to it. A presented screen vanished → stop.
    private func screensChanged() {
        pipeline?.retryCaptureNow("screens changed")
        let externals = AppDelegate.externalScreens()
        if let p = pipeline, let tv = p.output.tv, !externals.contains(where: { $0.id == tv }) {
            Log.warn("presentation screen \(tv) disconnected")
            stopPresenting()
        }
        let keys = Set(externals.map { AppDelegate.screenKey($0.id) })
        let fresh = externals.filter { !knownExternals.contains(AppDelegate.screenKey($0.id)) }
        knownExternals = keys
        refreshMenu()
        guard let tv = fresh.first, pipeline?.output == .proxy else { return }
        offerPresent(to: tv)
    }

    private func offerPresent(to tv: (id: CGDirectDisplayID, name: String)) {
        let mirrored = Mirroring.isMirrored(tv.id)
        let last = UserDefaults.standard.string(forKey: "presentMode") == "mirror" ? 1 : 0
        Log.info("external screen connected: \(tv.name) (\(tv.id)) mirrored=\(mirrored)")
        alerts.show(title: "\(tv.name) connected — present with masks?",
                    detail: mirrored ? "It's mirroring right now; sharemask will switch it to a separate display and back when you stop."
                                     : "Extend: drag windows onto it, masked parts come out pixellated. Mirror: it shows your screen, masked.",
                    primary: "Present", secondary: "Not now", timeout: 60,
                    choices: ["Masked extend — drag windows onto it", "Masked mirror — it shows your screen"], selected: last,
                    onChoice: { [weak self] i in self?.pendingPresentMirror = (i == 1) },
                    onPrimary: { [weak self] in self?.present(tv: tv.id, mirror: self?.pendingPresentMirror ?? (last == 1)) },
                    onSecondary: {})
    }
    private var pendingPresentMirror: Bool?

    // MARK: macOS share picker

    private let pickerPrompt = PromptPanel()
    private var pickerWatch: Timer?
    private var pickerOpen = false

    /// While the sharemask screen exists, notice macOS's share picker (2×/s, from the window list
    /// the tracker already polls) and offer to pick the sharemask screen in it.
    private func updatePickerWatch(_ up: Bool) {
        pickerWatch?.invalidate(); pickerWatch = nil
        pickerOpen = false
        pickerPrompt.dismiss()
        guard up else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in   // the new screen takes a moment to list
            if let id = self?.pipeline?.guardedDisplayID, let n = SharePickerAssist.listedNumber(of: id) {
                Log.info("sharemask screen is display \(id); apps that number screens list it as “Screen \(n)”")
            }
        }
        pickerWatch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkPicker() }
    }

    private func checkPicker() {
        guard let p = pipeline, p.output == .proxy, let id = p.guardedDisplayID else { return }
        let open = SharePickerAssist.pickerShowing(on: id, windows: p.tracker.latest.windows)
        guard open != pickerOpen else { return }
        pickerOpen = open
        Log.info("macOS share picker \(open ? "opened" : "closed")")
        guard open else { pickerPrompt.dismiss(); return }
        showPickerPrompt(on: p.source.id)
    }

    /// A click-through hint: the picker swallows clicks while it's open, so the action is ⌃⌥S.
    private func showPickerPrompt(on display: CGDirectDisplayID) {
        pickerPrompt.show(title: "Press ⌃⌥S to share the sharemask screen",
                          detail: AXIsProcessTrusted() ? "It's invisible, so it can't be clicked in the picker. ⌃⌥S picks it for you."
                                                       : "It's invisible, so it can't be clicked. ⌃⌥S needs Accessibility (System Settings ▸ Privacy & Security).",
                          primary: "", secondary: "", timeout: 120,
                          level: .screenSaver, topOffset: 190, icon: "rectangle.on.rectangle", on: display,
                          onPrimary: {}, onSecondary: {})
    }

    /// ⌃⌥S: press "Share sharemask" in macOS's picker.
    private func shareOwnScreen(fromKey: Bool) {   // fromKey: for the log only
        guard let p = pipeline, p.output == .proxy, let id = p.guardedDisplayID else { return }
        pickerPrompt.dismiss()
        Log.info("share picker assist: requested (\(fromKey ? "⌃⌥S" : "button"))")
        SharePickerAssist.pressShareButton(on: id)
    }

    // MARK: Session keys (simple ⌃⌥ combos, only while capturing/presenting)

    private func updateSessionKeys() {
        let want = pipeline?.state.isRunning ?? false
        guard want != sessionKeysOn else { return }
        sessionKeysOn = want
        if want {
            let main = DispatchQueue.main
            hotkeys.set(.sPanic, combo: "ctrl+alt+B") { [weak self] in main.async { self?.togglePanic() } }
            hotkeys.set(.sToggle, combo: "ctrl+alt+M") { [weak self] in main.async { self?.toggleRegions() } }
            hotkeys.set(.sReveal, combo: "ctrl+alt+R") { [weak self] in main.async { self?.toggleReveal() } }
            hotkeys.set(.sRevealAll, combo: "ctrl+alt+shift+R",
                        handler: { [weak self] in main.async { self?.setReveal(true, all: true) } },
                        onRelease: { [weak self] in main.async { self?.setReveal(false) } })
            hotkeys.set(.sAllowlist, combo: "ctrl+alt+A") { [weak self] in main.async { self?.toggleAllowlist() } }
            hotkeys.set(.sEnd, combo: "ctrl+alt+X") { [weak self] in main.async { self?.endSessionKey() } }
            hotkeys.set(.sAllOn, combo: "ctrl+alt+0") { [weak self] in main.async { self?.reenableAllMasks() } }
            hotkeys.set(.sShare, combo: "ctrl+alt+S") { [weak self] in main.async { self?.shareOwnScreen(fromKey: true) } }
            hotkeys.set(.sKeys, combo: "ctrl+alt+K") { [weak self] in main.async { self?.keysPanel.show(on: self?.launch.source.id ?? CGMainDisplayID()) } }
            let numbered: [Hotkeys.Action] = [.sMask1, .sMask2, .sMask3, .sMask4, .sMask5, .sMask6, .sMask7, .sMask8, .sMask9]
            for (i, a) in numbered.enumerated() {
                hotkeys.set(a, combo: "ctrl+alt+\(i + 1)") { [weak self] in main.async { self?.toggleNumberedMask(i) } }
            }
            Log.info("session keys on (⌃⌥B/M/R/⇧R/A/X/S/0-9/K)")
            if !shownKeysThisLaunch {
                shownKeysThisLaunch = true
                keysPanel.show(on: launch.source.id)
            }
        } else {
            Hotkeys.Action.session.forEach { hotkeys.unregister($0) }
            clearReveal()
            Log.info("session keys off")
        }
    }

    /// Apps in the order shown (numbered) in the Masks menu.
    private var numberedApps: [String] { config.config.apps.keys.sorted() }

    private func toggleNumberedMask(_ i: Int) {
        let apps = numberedApps
        guard i < apps.count else { Log.info("⌃⌥\(i + 1): no app #\(i + 1)"); return }
        toggleMask(apps[i])
    }

    private func reenableAllMasks() {
        options.disabled.removeAll()
        revealToggled.removeAll(); revealHeld = nil
        applyReveal()
        Log.info("all masks re-enabled")
    }

    private func endSessionKey() {
        if pipeline?.output != .proxy { stopPresenting() } else { endShare(confirm: false) }
    }

    // MARK: Test hooks (development only; flags never set in normal use)

    private func runTestHooks() {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        if let mode = value("--present") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let tv = AppDelegate.externalScreens().first else { Log.error("test: no external screen"); return }
                self?.present(tv: tv.id, mirror: mode == "mirror")
            }
        }
        if let dir = value("--snapshot-screen") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.snapshotOutputScreen(to: dir) }
        }
        // --script "3:start,8:end,12:start,16:end" — timed actions for reproducing bug reports.
        if let script = value("--script") ?? ProcessInfo.processInfo.environment["SHAREMASK_TEST_SCRIPT"] {
            for step in script.split(separator: ",") {
                let parts = step.split(separator: ":")
                guard parts.count == 2, let t = Double(parts[0]) else { continue }
                let action = String(parts[1])
                DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.scriptAction(action) }
            }
        }
        if args.contains("--selftest-keys") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.selftestKeys() }
        }
    }

    /// App used by App lock tests (Activity Monitor: opens straight to a window and stays in the
    /// Dock when its window is closed — like WhatsApp).
    static let testAppID = "com.apple.ActivityMonitor"
    static let testAppPath = "/System/Applications/Utilities/Activity Monitor.app"

    private func scriptAction(_ action: String) {
        guard let p = pipeline else { return }
        Log.info("script: \(action)")
        switch action {
        case "start": toggleProxy()                       // same as the menu's Start capturing
        case "stop": toggleProxy()
        case "end": endShare(confirm: false)              // same as End share now / ⌃⌥X
        case "present-extend", "present-mirror":
            if let tv = AppDelegate.externalScreens().first { present(tv: tv.id, mirror: action == "present-mirror") }
        case "stop-present": stopPresenting()
        case "sim-display-sleep": pipeline?.simulateDisplaySleepForTesting(failures: 3)
        case "sim-display-sleep-long": pipeline?.simulateDisplaySleepForTesting(failures: 1000)
        case "sim-wake": pipeline?.failStartsForTesting = 0; pipeline?.retryCaptureNow("screens woke up (test)")
        case "pipeline-state": Log.info("test: pipeline state \(pipeline.map { "\($0.state)" } ?? "none") output \(pipeline.map { "\($0.output)" } ?? "-")")
        case "lock-setup-demo":  // test: a few locked apps for screenshots
            locker.update { $0.enabled = true; $0.apps = [AppDelegate.testAppID, "com.apple.Notes", "com.apple.Photos"]; $0.keepAlive = false }
        case "lock-setup":       // test: throwaway password, lock TextEdit, App lock on
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = [AppDelegate.testAppID]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "lock-setup-keepalive":
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = [AppDelegate.testAppID]; $0.relockMinutes = 0; $0.keepAlive = true }
            afterKeepAliveSettingChange()
        case "lock-legacy-setup":   // test: ≤ 0.2.12-style settings in the Keychain, with a password
            var c = AppLockConfig(); c.enabled = true; c.apps = [AppDelegate.testAppID]; c.keepAlive = false; c.relockMinutes = 60
            c.passwordHash = AppLockStore.hash("test1234")
            AppLockStore.writeLegacyForTesting(c)
        case "keychain-allow":   // test: macOS now allows access; then "Try again"
            AppLockStore.simulateDenied = false
            locker.retryLoad()
        case "lock-state":
            Log.info("script: lock state unreadable=\(locker.settingsUnreadable) enabled=\(locker.config.enabled) apps=\(locker.config.apps) hasPassword=\(locker.config.hasPassword) file=\(FileManager.default.fileExists(atPath: AppLockStore.fileURL.path)) fileHasHash=\((try? String(contentsOf: AppLockStore.fileURL, encoding: .utf8))?.contains("passwordHash") ?? false) legacyLeft=\(AppLockStore.hasSavedConfig && !FileManager.default.fileExists(atPath: AppLockStore.fileURL.path))")
        case "try-change":   // test: a settings change while unreadable must not save
            locker.update { $0.relockMinutes = 7 }
        case "remove-password": _ = locker.setPassword(nil)
        case "lock-setup-fighter":   // test: lock the Steam stand-in (re-activates itself when hidden)
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = ["dev.sharemask.fightertest"]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "lock-fighter-now": locker.lockNow("dev.sharemask.fightertest")
        case "activate-fighter": NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.fightertest").first?.activate()
        case "lock-setup-stubborn":   // test: lock a stand-in whose window ignores hiding (a hide that didn't take)
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = ["dev.sharemask.stubborntest", AppDelegate.testAppID]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "activate-stubborn": NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.stubborntest").first?.activate()
        case "activate-testapp": NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first?.activate()
        case "focus-state":
            let st = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.stubborntest").first
            Log.info("script: focus front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") sharemaskActive=\(NSApp.isActive) card=\(locker.card.subject ?? "none") stubborn=\(st.map { $0.isHidden ? "hidden" : "visible" } ?? "not running")")
        case "cancel-card": locker.card.close(result: false)
        case "steal-focus":   // test: another app takes focus while the card / prompt is up, then the card's check
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.locker.card.regainFocus() }
        case "cover-stubborn": locker.coverForTesting("dev.sharemask.stubborntest")
        case "lock-setup-family":   // test: lock the Steam-like stand-in (its window belongs to a helper)
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = ["dev.sharemask.familytest"]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "activate-family": NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.familytest").first?.activate()
        case "lock-family-now": locker.lockNow("dev.sharemask.familytest")
        case "lock-setup-ghost":   // test: lock a stand-in that leaves an empty box Accessibility doesn't list (WhatsApp after a wa.me link)
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = ["dev.sharemask.ghosttest"]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "activate-ghost": NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.ghosttest").first?.activate()
        case "lock-setup-steam":   // test on the owner's real Steam (test store; lock-teardown undoes it)
            setLockPassword("test1234")
            locker.update { $0.enabled = true; $0.apps = ["com.valvesoftware.steam"]; $0.relockMinutes = 60; $0.keepAlive = false }
        case "activate-steam":
            (NSRunningApplication.runningApplications(withBundleIdentifier: "com.valvesoftware.steam.helper").first { $0.processIdentifier > 0 }
             ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.valvesoftware.steam").first)?.activate()
        case "click-cover-stubborn": locker.clickCoverForTesting("dev.sharemask.stubborntest")
        case "lock-teardown":
            locker.update { $0 = AppLockConfig() }
            afterKeepAliveSettingChange()
            if CommandLine.arguments.contains("--lock-test-store") { AppLockStore.deleteTestEntry() }
        case "open-textedit": NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: AppDelegate.testAppPath), configuration: .init())
        case "wrong-password": locker.card.submitForTesting("nope")
        case "minimize", "close-windows":
            guard let te = NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first else { break }
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(AXUIElementCreateApplication(te.processIdentifier), kAXWindowsAttribute as CFString, &v)
            for w in (v as? [AXUIElement]) ?? [] {
                if action == "minimize" {
                    AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                } else {
                    var btn: CFTypeRef?
                    if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &btn) == .success, let b = btn {
                        AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString)
                    }
                }
            }
        case "delay-30": locker.update { $0.closeRelockSeconds = 30 }
        case "delay-instant": locker.update { $0.closeRelockSeconds = 0 }
        case "lock-notif-test":   // test: lock Script Editor (osascript's notifications) with previews hidden
            locker.update { $0.enabled = true; $0.apps = ["com.apple.ScriptEditor2"]; $0.keepAlive = false; $0.hideNotifications = true }
        case "snap-banner":       // test: screenshot of the screen area of the first banner (what the user sees)
            guard let b = notifications.banners.first else { Log.error("snap-banner: no banner"); break }
            let path = (ProcessInfo.processInfo.environment["SHAREMASK_SNAP_DIR"] ?? NSTemporaryDirectory()) + "/banner.png"
            if #available(macOS 15.2, *) {
                SCScreenshotManager.captureImage(in: b.frame.insetBy(dx: -10, dy: -10)) { img, err in
                    guard let img = img else { Log.error("snap-banner failed: \(String(describing: err))"); return }
                    try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    Log.info("snap-banner written to \(path)")
                }
            }
        case "dump-overlays":   // research: every non-normal-layer window right now
            var cache: [pid_t: String?] = [:]
            for w in WindowTracker.copyOnScreenWindows(bundleCache: &cache) where w.layer != 0 {
                let owner = NSRunningApplication(processIdentifier: w.pid)?.localizedName ?? "pid \(w.pid)"
                Log.info("overlay win \(w.windowID) owner=\(owner) bundle=\(w.bundleID ?? "?") layer=\(w.layer) bounds=\(Int(w.boundsPoints.minX)),\(Int(w.boundsPoints.minY)) \(Int(w.boundsPoints.width))x\(Int(w.boundsPoints.height)) title=\(w.title ?? "")")
            }
        case "dump-nc":   // research: what can we see of notification banners?
            var cache: [pid_t: String?] = [:]
            for w in WindowTracker.copyOnScreenWindows(bundleCache: &cache) where w.bundleID == RegionResolver.notificationCenterBundleID {
                Log.info("nc window \(w.windowID) layer=\(w.layer) bounds=\(w.boundsPoints) title=\(w.title ?? "")")
            }
            if let nc = NSRunningApplication.runningApplications(withBundleIdentifier: RegionResolver.notificationCenterBundleID).first {
                func dump(_ el: AXUIElement, _ depth: Int) {
                    guard depth < 9 else { return }
                    func attr(_ a: String) -> String? {
                        var v: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success, let x = v else { return nil }
                        if let str = x as? String { return str.isEmpty ? nil : str }
                        return nil
                    }
                    let role = attr(kAXRoleAttribute) ?? "?"
                    if role == "AXMenuBar" { return }
                    var posV: CFTypeRef?, sizeV: CFTypeRef?
                    var frame = ""
                    if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posV) == .success,
                       AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeV) == .success {
                        var p = CGPoint.zero, sz = CGSize.zero
                        AXValueGetValue(posV as! AXValue, .cgPoint, &p); AXValueGetValue(sizeV as! AXValue, .cgSize, &sz)
                        frame = " @\(Int(p.x)),\(Int(p.y)) \(Int(sz.width))x\(Int(sz.height))"
                    }
                    let bits = [attr(kAXTitleAttribute).map { "title=\($0)" }, attr(kAXValueAttribute).map { "value=\($0)" },
                                attr(kAXDescriptionAttribute).map { "desc=\($0)" }, attr(kAXIdentifierAttribute).map { "id=\($0)" },
                                attr(kAXSubroleAttribute).map { "sub=\($0)" }].compactMap { $0 }.joined(separator: " ")
                    Log.info("nc ax " + String(repeating: "  ", count: depth) + role + frame + " " + bits)
                    var kids: CFTypeRef?
                    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] {
                        for c in k { dump(c, depth + 1) }
                    }
                }
                dump(AXUIElementCreateApplication(nc.processIdentifier), 0)
            }
        case "desktop-check":
            for b in [AppDelegate.testAppID, "net.whatsapp.WhatsApp"] {
                if let a = NSRunningApplication.runningApplications(withBundleIdentifier: b).first {
                    Log.info("script: \(b) on another desktop = \(locker.isOnAnotherDesktop(a)) (shown desktops \(SMCurrentSpaces()))")
                }
            }
        case "fullscreen-away-back":   // the reported case: app on its own desktop, user swipes away and back
            guard let te = NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first else { break }
            te.activate()
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(AXUIElementCreateApplication(te.processIdentifier), kAXWindowsAttribute as CFString, &v)
            guard let w = (v as? [AXUIElement])?.first else { break }
            AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, kCFBooleanTrue)
            Log.info("script: test app → full screen (own desktop)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate(options: .activateAllWindows)
                Log.info("script: switched away to Finder's desktop")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.scriptAction("desktop-check") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    te.activate()
                    Log.info("script: back to the test app's desktop")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, kCFBooleanFalse)
                        Log.info("script: test app out of full screen")
                    }
                }
            }
        case "app-close-30": appLockCommand("appSetting", "\(AppDelegate.testAppID)|close|30")
        case "app-close-0": appLockCommand("appSetting", "\(AppDelegate.testAppID)|close|0")
        case "app-hide-notifs": appLockCommand("appSetting", "\(AppDelegate.testAppID)|notifications|1")
        case "open-lock-settings": mainWindow.show(); updateModel(); model.openLockApp = AppDelegate.testAppID
        case "snap-main-area":   // screenshot of the main window plus the popover beside it
            if let n = mainWindow.windowNumber, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(n)) as? [[String: Any]])?.first,
               let b = (info[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }) {
                let path = (ProcessInfo.processInfo.environment["SHAREMASK_SNAP_DIR"] ?? NSTemporaryDirectory()) + "/lock-settings.png"
                if #available(macOS 15.2, *) {
                    SCScreenshotManager.captureImage(in: CGRect(x: b.minX + b.width * 0.35, y: b.minY + 60, width: b.width * 0.65 + 400, height: b.height - 40)) { img, _ in
                        guard let img = img else { return }
                        try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        Log.info("snap-main-area written")
                    }
                }
            }
        case "move-to-second":   // test: put the test app's window on the external monitor (own Spaces)
            guard let te = NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first,
                  let ext = NSScreen.screens.first(where: { $0 != NSScreen.screens.first }) else { break }
            let top = NSScreen.screens[0].frame.maxY   // AX uses top-left origin on the primary screen
            var v: CFTypeRef?
            AXUIElementCopyAttributeValue(AXUIElementCreateApplication(te.processIdentifier), kAXWindowsAttribute as CFString, &v)
            for w in (v as? [AXUIElement]) ?? [] {
                var p = CGPoint(x: ext.frame.minX + 80, y: top - ext.frame.maxY + 80)
                if let val = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, val) }
            }
            Log.info("script: test app window → \(ext.localizedName)")
        case "focus-finder": NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        case "pick-full":   // test: region editor on the full-screen stand-in
            if let a = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.sharemask.fulltest").first { pickRegion(pid: a.processIdentifier, bundleID: "dev.sharemask.fulltest") }
        case "picker-state": Log.info("script: picker \(picker?.debugState() ?? "not open")")
        case "picker-esc": picker?.cancelForTesting()
        case "preview": togglePreview()
        case "preview-state":
            Log.info("script: preview \(preview.debugState())")
            let num = preview.debugState()
            Task {
                let c = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let mine = c?.windows.filter { $0.owningApplication?.processID == getpid() }.map { "\($0.title ?? "-") \(Int($0.frame.width))x\(Int($0.frame.height))" } ?? []
                Log.info("script: ScreenCaptureKit lists sharemask windows: \(mine) (\(num.contains("window=") ? "" : ""))")
            }
        case "preview-big": preview.setSizeForTesting(NSSize(width: 1000, height: 674))
        case "preview-full": preview.setFullQualityForTesting(true)
        case "preview-low": preview.setFullQualityForTesting(false)
        case "preview-stay": preview.setFollowForTesting(false)
        case "show-only-finder": setShowOnly("com.apple.finder")
        case "show-all": setShowOnly(nil)
        case "hidden-black": setHiddenStyle("black")
        case "close-steam-window":   // test: the red close button on Steam's store window (as the owner did)
            for app in locker.family("com.valvesoftware.steam") {
                var v: CFTypeRef?
                AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute as CFString, &v)
                for w in (v as? [AXUIElement]) ?? [] {
                    var b: CFTypeRef?
                    if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &b) == .success, let btn = b {
                        let r = AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                        Log.info("script: pressed close on a Steam window (\(r.rawValue))")
                    }
                }
            }
        case "cover-testapp": locker.coverForTesting(AppDelegate.testAppID)
        case "snapshot-cover":
            locker.snapshotCoverForTesting("dev.sharemask.stubborntest", to: ProcessInfo.processInfo.environment["SHAREMASK_COVER_PNG"] ?? "/dev/null")
        case "click-cover-steam": locker.clickCoverForTesting("com.valvesoftware.steam")
        case "ax-dump-steam":   // research: Accessibility windows of Steam and its helpers (no titles)
            for app in locker.family("com.valvesoftware.steam") {
                var v: CFTypeRef?
                let r = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute as CFString, &v)
                let wins = (v as? [AXUIElement]) ?? []
                let desc = wins.map { w -> String in
                    var sr: CFTypeRef?, sz: CFTypeRef?, mn: CFTypeRef?
                    AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &sr)
                    AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sz)
                    AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &mn)
                    var size = CGSize.zero
                    if let s = sz, CFGetTypeID(s) == AXValueGetTypeID() { AXValueGetValue(s as! AXValue, .cgSize, &size) }
                    return "\(sr as? String ?? "?") \(Int(size.width))x\(Int(size.height))\((mn as? Bool) == true ? " minimized" : "")"
                }
                Log.info("script: AX \(app.bundleIdentifier ?? "?") pid \(app.processIdentifier) policy \(app.activationPolicy.rawValue) (\(r.rawValue)): \(desc)")
            }
        case "regions-summary":
            let r = p.regionsForTesting()
            var modes: [String: Int] = [:]
            for x in r { let k: String; switch x.mode { case .solid: k = "black"; case .blur: k = "blur"; case .pixellate: k = "pixellate" }; modes[k, default: 0] += 1 }
            let area = r.reduce(0.0) { $0 + Double($1.rect.width * $1.rect.height) }
            let total = Double(p.source.geometry.pixelSize.width * p.source.geometry.pixelSize.height)
            Log.info("script: regions \(r.count) \(modes.sorted { $0.key < $1.key }) covering ~\(Int(100 * area / max(total, 1)))% (overlaps counted twice)")
        case "picker-click-overlay": picker?.frontOverlayForTesting()
        case "picker-key-esc":   // test: a real Esc key event through AppKit's routing (reaches only the key window)
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: "\u{1b}",
                                        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 0x35) {
                Log.info("script: sending Esc (key window: \(NSApp.keyWindow.map { String(describing: type(of: $0)) } ?? "none"))")
                NSApp.sendEvent(e)
            }
        case "picker-probe": SharePickerProbe.shared.present()   // test: macOS's share picker, from sharemask
        case "hit-picker":   // research: Accessibility elements in the picker's controls on our screen
            guard let id = p.guardedDisplayID else { break }
            let b = CGDisplayBounds(id)
            let sys = AXUIElementCreateSystemWide()
            var seen = Set<String>()
            for y in stride(from: b.minY + 4, to: b.minY + 170, by: 8) {
                for x in stride(from: b.minX + 4, to: b.maxX, by: 24) {
                    var el: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(sys, Float(x), Float(y), &el) == .success, let e = el else { continue }
                    var role: CFTypeRef?, desc: CFTypeRef?, title: CFTypeRef?, ident: CFTypeRef?, pos: CFTypeRef?, size: CFTypeRef?
                    AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
                    AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &desc)
                    AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &title)
                    AXUIElementCopyAttributeValue(e, kAXIdentifierAttribute as CFString, &ident)
                    AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos)
                    AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &size)
                    var pid: pid_t = 0; AXUIElementGetPid(e, &pid)
                    let key = "\(pid) \(role as? String ?? "?") d=\(desc as? String ?? "") t=\(title as? String ?? "") id=\(ident as? String ?? "") \(pos.map { "\($0)" } ?? "") \(size.map { "\($0)" } ?? "")"
                    if seen.insert(key).inserted { Log.info("picker hit @\(Int(x)),\(Int(y)): " + key.replacingOccurrences(of: "\n", with: " ")) }
                }
            }
        case "show-picker-prompt": showPickerPrompt(on: p.source.id)   // test: the prompt without a picker
        case "inject-test-regions":   // test: in-memory only (not saved) — a left sidebar mask for the test app
            var cfg = config.config
            cfg.apps[AppDelegate.testAppID] = AppPreset(regions: [PresetRegion(name: "sidebar", rect: CGRect(x: 0, y: 0, width: 0.3, height: 1), mode: cfg.defaultMode)], whenFrontmostOnly: false)
            p.config = cfg
        case "log-test-regions":
            let wins = p.tracker.latest.windows.filter { $0.bundleID == AppDelegate.testAppID && $0.isNormalVisible }
            let regs = p.regionsForTesting()
            let win = wins.first.map { "\(Int($0.boundsPoints.width * p.source.geometry.scale))x\(Int($0.boundsPoints.height * p.source.geometry.scale))" } ?? "none"
            Log.info("script: regions on screen (test app window \(win) px): \(regs.map { "\(Int($0.rect.width))x\(Int($0.rect.height))" }) peeked=\(options.peeked.sorted()) revealed=\(options.revealed.sorted()) note=\(revealNote.isVisible)")
        case "toggle-reveal-test-app": toggleReveal(for: AppDelegate.testAppID)   // test: ⌃⌥R as if it were in front
        case "toggle-reveal-finder": toggleReveal(for: "com.apple.finder")
        case "activate-test-app": NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first?.activate()
        case "reveal-down", "reveal-up", "reveal-all-down", "reveal-all-up":   // test: real ⌃⌥R / ⌃⌥⇧R presses
            let src = CGEventSource(stateID: .hidSystemState)
            let e = CGEvent(keyboardEventSource: src, virtualKey: 15, keyDown: action.hasSuffix("down"))
            e?.flags = action.hasPrefix("reveal-all") ? [.maskControl, .maskAlternate, .maskShift] : [.maskControl, .maskAlternate]
            e?.post(tap: .cghidEventTap)
        case "key-ctrl-alt-s":   // test: real ⌃⌥S key press
            let src = CGEventSource(stateID: .hidSystemState)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 1, keyDown: down); e?.flags = [.maskControl, .maskAlternate]
                e?.post(tap: .cghidEventTap)
            }
        case "press-share":   // test: press the picker's "Share sharemask" button
            if let id = p.guardedDisplayID { SharePickerAssist.pressShareButton(on: id) }
        case "show-main": mainWindow.show()
        case "close-main": mainWindow.closeForTesting()
        case "relock-test-app": locker.lockNow(AppDelegate.testAppID)
        case "close-soon-after-open":   // window appears, then closed 0.8 s later (inside the settle period)
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: AppDelegate.testAppPath), configuration: .init())
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.scriptAction("close-windows") }
        case "cmd-w":   // test: real ⌘W key press (needs Accessibility)
            let src = CGEventSource(stateID: .hidSystemState)
            let down = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: true); down?.flags = .maskCommand
            let up = CGEvent(keyboardEventSource: src, virtualKey: 13, keyDown: false); up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
        case "edit-locked":   // test: open the region editor for the (locked, hidden) test app
            if let a = NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first {
                pickRegion(pid: a.processIdentifier, bundleID: AppDelegate.testAppID)
            }
        case "picker-cancel": picker?.cancelForTesting()
        case "close-test-app-window": self.scriptAction("close-windows")
        case "close-reopen-frontmost":   // the real case: app stays frontmost, window closed, reopened from the Dock
            NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                Log.info("script: frontmost before close = \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
                self.scriptAction("close-windows")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    Log.info("script: frontmost before reopen = \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
                    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: AppDelegate.testAppPath), configuration: .init())
                }
            }
        case "close-reopen-fast":   // red button, then Dock-style reopen 0.3 s later
            self.scriptAction("close-windows")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.scriptAction("open-textedit") }
        case "quit-textedit": NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first?.terminate()
        case "lock-app":
            NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first?.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.locker.lockFrontmost() }
        case "password": locker.card.submitForTesting("test1234")
        case "lockall": locker.lockAll(reason: "script")
        case "quit": NSApp.terminate(nil)
        case "source-tv":
            if let tv = AppDelegate.realScreens().first(where: { CGDisplayIsBuiltin($0.id) == 0 }) { chooseScreen(tv.id) }
        default: break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            Log.info("script screens: all=\(AppDelegate.realScreens().map { $0.name }) shareable=\(AppDelegate.shareableScreens().map { $0.name }) airplay=\(AppDelegate.airPlayConnected) ignoreWatcher=\(p.output != .proxy || p.recentlyReconfigured || AppDelegate.airPlayConnected)")
            let te = NSRunningApplication.runningApplications(withBundleIdentifier: AppDelegate.testAppID).first
            var wins = -1
            if let te = te { var v: CFTypeRef?; AXUIElementCopyAttributeValue(AXUIElementCreateApplication(te.processIdentifier), kAXWindowsAttribute as CFString, &v); wins = (v as? [AXUIElement])?.count ?? 0 }
            Log.info("script textedit windows (AX, incl. minimized): \(wins)")
            Log.info("script lock: active=\(self.locker.isActive) apps=\(self.locker.config.apps) unlocked=\(self.locker.unlockedApps) card=\(self.locker.card.subject ?? "none") textedit=\(te.map { $0.isHidden ? "hidden" : "visible" } ?? "not running") agent=\(KeepAlive.runningUnderAgent)")
            Log.info("script state after \(action): state=\(p.state) output=\(p.output) source=\(p.source.id) proxy=\(p.virtualDisplay.map { "\($0.displayID)" } ?? "none") presenter=\(p.presenter != nil) saved=\(UserDefaults.standard.string(forKey: "sourceScreen") ?? "none")")
        }
    }

    /// Screenshot of the presentation screen as the room sees it (our windows included).
    private func snapshotOutputScreen(to dir: String) {
        guard let tv = pipeline?.output.tv else { Log.error("test: not presenting"); return }
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let d = content.displays.first(where: { $0.displayID == tv }) else { return }
                let cfg = SCStreamConfiguration()
                cfg.width = d.width; cfg.height = d.height; cfg.showsCursor = false
                let img = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: d, excludingWindows: []), configuration: cfg)
                let url = URL(fileURLWithPath: dir).appendingPathComponent("screen.png")
                if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
                }
                Log.info("test: wrote \(url.path)")
            } catch { Log.error("test: snapshot failed \(error)") }
        }
    }

    /// Posts the session key combos as real keyboard events (needs Accessibility) and logs state.
    private func selftestKeys() {
        guard WindowEvacuator.isTrusted else { Log.error("selftest: needs Accessibility"); return }
        let src = CGEventSource(stateID: .hidSystemState)
        func press(_ key: CGKeyCode, hold: TimeInterval = 0.05, then: @escaping () -> Void) {
            let flags: CGEventFlags = [.maskControl, .maskAlternate]
            let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true); down?.flags = flags
            let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false); up?.flags = flags
            down?.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                up?.post(tap: .cghidEventTap)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: then)
            }
        }
        let p = pipeline!
        func log(_ what: String) { Log.info("selftest \(what): panic=\(p.panic) regions=\(p.regionsEnabled) allowlist=\(options.allowlistMode) disabled=\(options.disabled.sorted()) revealed=\(options.revealed.sorted())") }
        log("start")
        press(11) { log("after ⌃⌥B"); press(11) { log("after ⌃⌥B again")
        press(46) { log("after ⌃⌥M"); press(46) { log("after ⌃⌥M again")
        press(18) { log("after ⌃⌥1"); press(29) { log("after ⌃⌥0")
        press(0) { log("after ⌃⌥A"); press(0) { log("after ⌃⌥A again")
        holdR() } } } } } } } }
        func holdR() {
            let flags: CGEventFlags = [.maskControl, .maskAlternate]
            let down = CGEvent(keyboardEventSource: src, virtualKey: 15, keyDown: true); down?.flags = flags
            let up = CGEvent(keyboardEventSource: src, virtualKey: 15, keyDown: false); up?.flags = flags
            down?.post(tap: .cghidEventTap)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                log("while holding ⌃⌥R")
                up?.post(tap: .cghidEventTap)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { log("after releasing ⌃⌥R") }
            }
        }
    }

    // MARK: Stray windows on the proxy display

    private var strayCount = 0
    private var promptedStrayIDs: Set<CGWindowID> = []

    /// Runs every second (and right after the display appears). Auto-moves stray windows home when
    /// Accessibility is granted; otherwise surfaces them in the menu and asks once per window.
    private func checkStrays() {
        guard let p = pipeline else { return }
        let strays = p.strayWindows
        if strays.count != strayCount {
            Log.info("stray windows on proxy display: \(strayCount) → \(strays.count) (display \(p.virtualDisplay.map { "\($0.displayID)" } ?? "none"), tracker \(p.tracker.latest.windows.count) windows, AX \(WindowEvacuator.isTrusted))")
        }
        strayCount = strays.count
        guard !strays.isEmpty else { return }
        let home = CGDisplayBounds(pipeline?.source.id ?? launch.source.id).insetBy(dx: 40, dy: 60)
        if WindowEvacuator.isTrusted {
            WindowEvacuator.evacuate(strays, into: home)
            return
        }
        let fresh = strays.filter { !promptedStrayIDs.contains($0.windowID) }
        guard !fresh.isEmpty, !alerts.isVisible else { return }
        fresh.forEach { promptedStrayIDs.insert($0.windowID) }
        let names = Set(strays.compactMap { w in w.bundleID.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first?.localizedName } })
        Log.warn("stray windows on proxy display: \(strays.map { "\($0.bundleID ?? "?")#\($0.windowID)" })")
        alerts.show(title: "\(names.sorted().joined(separator: ", ")) opened a window on the hidden sharemask display",
                    detail: "You can't see it there. Allow sharemask to move such windows back automatically (Accessibility), or remove the display now (ends a share in progress).",
                    primary: "Allow auto-move", secondary: "Remove display", timeout: 60,
                    onPrimary: { WindowEvacuator.requestTrust() },
                    onSecondary: { [weak self] in self?.bringBackStrays(forceRemove: true) })
    }

    /// Menu action. Moves windows home if allowed; otherwise removes the display (macOS then moves
    /// them home itself). Capture resumes later through the normal meeting flow / Start.
    private func bringBackStrays(forceRemove: Bool = false) {
        guard let p = pipeline else { return }
        if !forceRemove && WindowEvacuator.isTrusted {
            let n = WindowEvacuator.evacuate(p.strayWindows, into: CGDisplayBounds(pipeline?.source.id ?? launch.source.id).insetBy(dx: 40, dy: 60))
            Log.info("bring back: moved \(n) window(s)")
        } else {
            Log.info("bring back: removing proxy display so macOS returns its windows")
            if p.state.isRunning || p.state == .starting { meetings?.userStoppedManually() }
            p.tearDownDisplay()
        }
        refreshMenu()
    }

    // MARK: Alerts

    private func showFatal(_ message: String) {
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "sharemask cannot create its virtual display"
        a.informativeText = message + "\n\nThe private CoreGraphics virtual display API this build relies on is unavailable or failed. sharemask will stay in the menu bar but cannot start the proxy display."
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
