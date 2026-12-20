import AppKit
import OSLog
import ServiceManagement
import UserNotifications
import WebKit

private let portal = URL(string: "https://www.alditalk-kundenportal.de/portal/auth/uebersicht/")!
private let trustedHosts: Set<String> = [
    "www.alditalk-kundenportal.de", "alditalk-kundenportal.de", "login.alditalk-kundenbetreuung.de"
]
private let world = WKContentWorld.defaultClient

struct Reading: Decodable {
    let state: String
    let display: String?
    let gb: Double?
    let eligible: Bool?
    let diagnostic: String?
    let refreshSafe: Bool?
    let dialogOpen: Bool?
}

@MainActor
func makeWebView(persistent: Bool = true, monitor: Bool = true) -> WKWebView {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = persistent ? .default() : .nonPersistent()
    if monitor, #available(macOS 14.0, *) {
        // The account page populates its balance asynchronously after navigation.
        cfg.preferences.inactiveSchedulingPolicy = .none
    }
    let file = Bundle.main.url(forResource: "portal", withExtension: "js")!
    let js = "globalThis.aldiCanBook = \(monitor);\n" + (try! String(contentsOf: file, encoding: .utf8))
    cfg.userContentController.addUserScript(WKUserScript(
        source: js, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 735), configuration: cfg)
    web.allowsBackForwardNavigationGestures = false
    return web
}

@MainActor
func inspect(_ web: WKWebView, _ action: String, fixture: Bool = false,
                     _ result: @escaping (Reading?) -> Void) {
    web.callAsyncJavaScript("return globalThis.aldiPage?.(action, fixture)",
                            arguments: ["action": action, "fixture": fixture],
                            in: nil, in: world) { response in
        if let obj = try? response.get(), JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(withJSONObject: obj) {
            result(try? JSONDecoder().decode(Reading.self, from: data))
        } else {
            result(nil)
        }
    }
}

@MainActor
private final class Monitor: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let web: WKWebView
    private lazy var portalWeb = makeWebView(persistent: fixture == nil, monitor: false)
    private let defaults: UserDefaults
    private let fixture: String?
    private let testSuite: String?
    private var workerWindow: NSWindow!
    private let log = Logger(subsystem: "local.rong.alditalk.monitor", category: "background")
    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let headline = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let activity = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let renewItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let renewalHistoryItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private lazy var refreshItem = command("立即刷新", #selector(refreshNow), "r")
    private lazy var hidePortalItem = command("收起门户窗口", #selector(hidePortal))
    private lazy var pauseItem = command("暂停监控", #selector(togglePause))
    private lazy var autoItem = command("自动续免费 1 GB", #selector(toggleAuto))
    private lazy var warnItem = command("登录失效时通知我", #selector(toggleNotifications))
    private lazy var startupItem = command("随 Mac 登录启动", #selector(toggleStartup))
    private var window: NSWindow!
    private var timer: Timer?
    private var deadline: Timer?
    private var epoch = 0
    private var pendingNavigation: WKNavigation?
    private var reading: Reading?
    private var lastChecked: Date?
    private var portalSyncInFlight = false
    private var lastPortalSync = Date.distantPast
    private var summary = "正在连接 ALDI TALK…"
    private var state = "working"
    private var sleeping = false
    private var loginAlerted = false
    private var autoBusy = false
    private var autoReview: String?
    private var holdUntil = Date.distantPast
    private var paused: Bool { defaults.bool(forKey: "paused") }
    private var automatic: Bool { defaults.bool(forKey: "automatic") }
    private var verification: [String: Double]? { defaults.dictionary(forKey: "verification") as? [String: Double] }

    init(fixture: String? = nil) {
        self.fixture = fixture
        web = makeWebView(persistent: fixture == nil)
        if fixture != nil {
            let suite = "local.rong.alditalk.test." + UUID().uuidString
            testSuite = suite
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(true, forKey: "automatic")
        } else {
            testSuite = nil
            defaults = .standard
        }
        super.init()
    }

    private func scan(_ action: String, _ result: @escaping (Reading?) -> Void) {
        inspect(web, action, fixture: fixture != nil, result)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 735),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "ALDI TALK · 官方门户"
        window.minSize = NSSize(width: 520, height: 420)
        window.isReleasedWhenClosed = false
        window.delegate = self
        portalWeb.navigationDelegate = self
        portalWeb.uiDelegate = self
        window.contentView = portalWeb
        window.center()
        let viewport = NSRect(x: 0, y: 0, width: 900, height: 735)
        // The real portal defers rendering when it considers the page hidden.
        // Keep a one-pixel, click-through host for the full-size worker viewport.
        let screen = NSScreen.main?.visibleFrame ?? viewport
        workerWindow = NSWindow(contentRect: NSRect(x: screen.maxX - 2, y: screen.maxY - 2,
                                                     width: 1, height: 1),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        workerWindow.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        host.wantsLayer = true
        host.layer?.masksToBounds = true
        web.autoresizingMask = []
        web.frame = viewport
        host.addSubview(web)
        workerWindow.contentView = host
        workerWindow.isOpaque = false
        workerWindow.backgroundColor = .clear
        workerWindow.alphaValue = 0.05
        workerWindow.hasShadow = false
        workerWindow.ignoresMouseEvents = true
        workerWindow.level = .statusBar
        workerWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        positionWorker()
        web.navigationDelegate = self

        status.button?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        status.menu = menu
        menu.autoenablesItems = false
        [headline, activity, lastItem, renewItem, renewalHistoryItem].forEach { $0.isEnabled = false; menu.addItem($0) }
        menu.addItem(.separator())
        menu.addItem(refreshItem)
        menu.addItem(command("打开门户 / 登录…", #selector(showPortal), "o"))
        menu.addItem(hidePortalItem)
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        [autoItem, warnItem, startupItem].forEach { menu.addItem($0) }
        menu.addItem(.separator())
        menu.addItem(command("退出 ALDI TALK 流量", #selector(quit), "q"))

        if fixture != nil {
            _ = Timer.scheduledTimer(withTimeInterval: 22, repeats: false) { _ in
                fputs("FAIL: automatic run did not verify a booking\n", stderr)
                exit(1)
            }
            refresh()
            return
        }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(recheckScreen), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(recheckScreen),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        UNUserNotificationCenter.current().delegate = self

        if paused { set("paused", "监控已暂停") }
        else { refresh() }
    }

    private func command(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func set(_ state: String, _ summary: String) {
        self.state = state
        self.summary = summary
        render()
    }

    private func render() {
        let amount = reading?.display
        let nowFresh = state == "ready" || state == "working"
        switch state {
        case "login": status.button?.title = "ALDI 登录"
        case "paused": status.button?.title = "ALDI 暂停"
        case "review": status.button?.title = "ALDI 检查"
        case "working" where summary == "正在检查官网…": status.button?.title = "ALDI 刷新…"
        default: status.button?.title = "ALDI " + (amount.map { nowFresh ? $0 : "~\($0)" } ?? "…")
        }
        status.button?.toolTip = summary
        headline.title = amount.map { "德国境内剩余：\($0)" } ?? "德国境内剩余：—"
        activity.title = summary
        lastItem.title = lastChecked.map { "上次读数：" + $0.formatted(date: .omitted, time: .standard) } ?? "上次读数：—"
        if let review = autoReview {
            renewItem.title = review
        } else if verification != nil {
            renewItem.title = "自动续：等待官网确认到账"
        } else if !automatic {
            renewItem.title = "自动续：已关闭"
        } else if state == "login" {
            renewItem.title = "自动续：等待登录"
        } else if paused {
            renewItem.title = "自动续：随监控暂停"
        } else if let gb = reading?.gb {
            if gb >= 1 { renewItem.title = "自动续：等待流量低于 1 GB" }
            else if reading?.dialogOpen == true { renewItem.title = "自动续：官网有弹窗，暂未点击" }
            else if reading?.eligible != true { renewItem.title = "自动续：等待官网 +1 GB 按钮可用" }
            else if Date() < holdUntil { renewItem.title = "自动续：等待下一次检查" }
            else { renewItem.title = "自动续：+1 GB 按钮已就绪" }
        } else {
            renewItem.title = "自动续：等待流量读数"
        }
        let last = defaults.object(forKey: "lastRenewal") as? Date
        renewalHistoryItem.isHidden = last == nil
        renewalHistoryItem.title = last.map { "上次确认续流量：" + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        hidePortalItem.isHidden = !window.isVisible
        refreshItem.isEnabled = !autoBusy
        pauseItem.title = paused ? "恢复监控" : "暂停监控"
        autoItem.state = automatic ? .on : .off
        warnItem.state = defaults.bool(forKey: "notifications") ? .on : .off
        startupItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func schedule(_ delay: TimeInterval, _ job: @escaping @MainActor () -> Void) {
        timer?.invalidate()
        let next = Timer(timeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { job() }
        }
        next.tolerance = min(3, max(0.1, delay / 10))
        timer = next
        RunLoop.main.add(next, forMode: .common)
    }

    private func invalidateWork() {
        epoch += 1
        timer?.invalidate()
        deadline?.invalidate()
        pendingNavigation = nil
    }

    private func overviewRequest() -> URLRequest {
        var parts = URLComponents(url: portal, resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "_t", value: String(Int64(Date().timeIntervalSince1970 * 1000)))]
        return URLRequest(url: parts.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
    }

    private func isOverview(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == portal.host &&
        url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
            portal.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func positionWorker() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let bounds = screen.visibleFrame
        let origin = NSPoint(x: bounds.minX + 8, y: bounds.maxY - 8)
        if workerWindow.frame.origin != origin { workerWindow.setFrameOrigin(origin) }
        workerWindow.orderFrontRegardless()
    }

    private func refresh(force: Bool = false) {
        guard !sleeping, !autoBusy, force || !paused else { return }
        positionWorker()
        invalidateWork()
        if let fixture {
            pendingNavigation = web.loadHTMLString(fixture, baseURL: nil)
            return
        }
        set("working", "正在检查官网…")
        // A new top-level load supersedes the older navigation, even while WebKit
        // is still loading a subresource. Epoch checks discard the older callbacks.
        pendingNavigation = web.load(overviewRequest())
        let id = epoch
        deadline = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.epoch == id else { return }
                self.invalidateWork()
                self.web.stopLoading()
                self.retrySlowly("官网响应较慢")
            }
        }
        render()
    }

    private func retrySlowly(_ text: String) {
        invalidateWork()
        autoBusy = false
        log.notice("Background check did not complete: \(text, privacy: .public)")
        set(paused ? "paused" : "error", paused ? "监控已暂停" : text)
        scheduleNext(90)
    }

    private func loginNeeded() {
        deadline?.invalidate()
        log.notice("Background check needs a website login")
        set("login", "请在官方门户登录")
        if !loginAlerted {
            notify("ALDI TALK 登录已过期", "点击通知，重新登录后会继续监控。", id: "aldi-login")
        }
        loginAlerted = true
        // Retry if the session changed outside this window. A sign-in in this app also
        // triggers a check from the portal's navigation delegate.
        scheduleNext(120)
    }

    private func poll(_ id: Int, attempt: Int = 0) {
        guard epoch == id, !sleeping else { return }
        scan("read") { [weak self] r in
            guard let self, self.epoch == id, !self.sleeping else { return }
            switch r?.state {
            case "login":
                self.loginNeeded()
            case "ok":
                guard let r else { return }
                self.use(r, id: id)
            default:
                if attempt < 12 {
                    self.schedule(1.25) { [weak self] in self?.poll(id, attempt: attempt + 1) }
                } else {
                    let host = self.web.url?.host ?? "unloaded"
                    let route = self.web.url?.path.hasPrefix("/portal/auth/uebersicht") == true ? "overview" : "other"
                    let detail = r?.diagnostic ?? r?.state ?? "no script response"
                    self.log.notice("Background probe: host=\(host, privacy: .public) route=\(route, privacy: .public) \(detail, privacy: .public)")
                    self.retrySlowly("暂未读到境内流量，请打开门户查看")
                }
            }
        }
    }

    private func use(_ value: Reading, id: Int) {
        deadline?.invalidate()
        reading = value
        lastChecked = Date()
        loginAlerted = false
        if fixture == nil {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["aldi-login"])
            log.notice("Domestic reading updated; automatic=\(self.automatic) portalVisible=\(self.window.isVisible) candidate=\(value.eligible == true)")
            syncOpenOverview()
        }

        if let verify = verification, let previous = verify["baseline"], let time = verify["time"] {
            if let current = value.gb, current >= previous + 0.5 {
                defaults.removeObject(forKey: "verification")
                defaults.set(Date(), forKey: "lastRenewal")
                log.notice("Automatic 1 GB top-up verified from the new official balance")
                holdUntil = Date().addingTimeInterval(60)
                autoReview = nil
                notify("ALDI TALK 已续 1 GB", "当前德国境内剩余 \(value.display ?? "—")。", id: "aldi-renewed")
                if testSuite != nil { finishAutomaticTest(value); return }
            } else if Date().timeIntervalSince1970 - time >= 180 {
                defaults.set(false, forKey: "automatic")
                autoReview = "续流量结果待核对，自动续已暂停"
                defaults.removeObject(forKey: "verification")
                notify("ALDI TALK 自动续已暂停", autoReview!, id: "aldi-review")
            } else {
                set("working", "等待官网更新流量读数…")
                scheduleNext(25)
                return
            }
        }

        if let _ = autoReview {
            set(paused ? "paused" : "ready", paused ? "监控已暂停" : "流量监控中 · 自动续已暂停")
            scheduleNext((value.gb ?? 100) < 1.20 ? 25 : 120)
            return
        }
        set(paused ? "paused" : "ready", paused ? "监控已暂停" : "流量监控中")
        if automatic, !paused, !autoBusy, Date() >= holdUntil,
           let gb = value.gb, gb < 1, value.eligible == true {
            attemptRenewal(id, baseline: gb)
        } else {
            scheduleNext((value.gb ?? 100) < 1.20 ? 25 : 120)
        }
    }

    private func scheduleNext(_ delay: TimeInterval) {
        guard !paused else { return }
        schedule(delay) { [weak self] in self?.refresh() }
    }

    private func attemptRenewal(_ id: Int, baseline: Double) {
        autoBusy = true
        // The first click can book 1 GB without a modal. Lock before sending it.
        defaults.set(["baseline": baseline, "time": Date().timeIntervalSince1970], forKey: "verification")
        render()
        scan("open") { [weak self] result in
            guard let self, self.epoch == id, !self.sleeping else { return }
            let reason = result?.diagnostic ?? result?.state ?? "no response"
            if result?.state == "opened" {
                self.log.notice("Automatic +1 GB button clicked; \(reason, privacy: .public)")
                self.schedule(0.9) { [weak self] in self?.followRenewal(id) }
            } else if result?.state == "notOpened" || result?.state == "loading" {
                self.log.notice("Automatic +1 GB skipped: \(reason, privacy: .public)")
                defaults.removeObject(forKey: "verification") // The page explicitly reported no click.
                self.autoBusy = false
                self.scheduleNext(25)
                self.render()
            } else {
                // Script execution may have overlapped a reload or process interruption.
                self.checkRenewalReading(id)
            }
        }
    }

    private func followRenewal(_ id: Int, attempt: Int = 0) {
        guard epoch == id, !sleeping else { return }
        guard automatic, !paused else {
            checkRenewalReading(id)
            return
        }
        scan("confirm") { [weak self] response in
            guard let self, self.epoch == id, !self.sleeping else { return }
            if response?.state == "submitted" {
                self.log.notice("Automatic confirmation of free 1 GB clicked")
                self.checkRenewalReading(id)
            } else if response?.state == "noDialog" || response?.state == "unverified" {
                if attempt < 4 {
                    self.schedule(0.65) { [weak self] in self?.followRenewal(id, attempt: attempt + 1) }
                } else if response?.state == "unverified" {
                    self.stopAuto("确认框未明确显示免费 1 GB，请检查官网")
                } else {
                    self.checkRenewalReading(id)
                }
            } else {
                self.checkRenewalReading(id)
            }
        }
    }

    private func checkRenewalReading(_ id: Int) {
        autoBusy = false
        set("working", "正在核对续流量是否到账…")
        scan("read") { [weak self] result in
            guard let self, self.epoch == id, !self.sleeping else { return }
            if let result, result.state == "ok" {
                self.use(result, id: id)
            } else {
                self.scheduleNext(15)
            }
        }
    }

    private func stopAuto(_ message: String) {
        invalidateWork()
        autoBusy = false
        defaults.set(false, forKey: "automatic")
        autoReview = message
        set("review", "请打开门户检查")
        notify("ALDI TALK 自动续已暂停", message, id: "aldi-review")
        scheduleNext(verification == nil ? 90 : 25)
    }

    @objc private func refreshNow() {
        log.notice("User requested a refresh")
        refresh(force: true)
    }

    @objc private func recheckScreen() {
        positionWorker()
        if state == "error" { refresh() }
    }

    private func syncOpenOverview() {
        guard window.isVisible, !portalWeb.isLoading, !portalSyncInFlight,
              Date().timeIntervalSince(lastPortalSync) >= 8,
              let url = portalWeb.url, isOverview(url), let target = reading?.display else { return }
        portalSyncInFlight = true
        inspect(portalWeb, "read") { [weak self] page in
            guard let self else { return }
            self.portalSyncInFlight = false
            guard self.window.isVisible, !self.portalWeb.isLoading, self.portalWeb.url == url,
                  self.reading?.display == target, page?.state == "ok",
                  page?.refreshSafe == true, page?.display != target else { return }
            self.lastPortalSync = Date()
            self.log.notice("Refreshing an open overview that still shows an older reading")
            self.portalWeb.load(self.overviewRequest())
        }
    }

    @objc private func showPortal() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if portalWeb.url == nil && !portalWeb.isLoading {
            portalWeb.load(overviewRequest())
        } else {
            syncOpenOverview()
        }
        render()
    }

    @objc private func togglePause() {
        defaults.set(!paused, forKey: "paused")
        timer?.invalidate()
        if paused {
            if autoBusy {
                // Keep the unresolved booking lock; pausing never permits a duplicate.
                invalidateWork()
                autoBusy = false
            }
            set("paused", "监控已暂停")
        } else {
            refresh(force: true)
        }
    }

    @objc private func toggleAuto() {
        if automatic {
            defaults.set(false, forKey: "automatic")
            if autoBusy { stopAuto("已关闭自动续，请查看官网") }
            render()
            return
        }
        let alert = NSAlert()
        alert.messageText = "开启自动续免费 1 GB？"
        alert.informativeText = "请先关闭 Edge 中这张卡的自动续脚本。德国境内流量低于 1 GB 时，应用会点官网套餐内的免费 +1 GB 按钮，并检查是否到账。如果官网弹出确认框，只会确认明确标为免费的订单。"
        alert.addButton(withTitle: "开启")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        autoReview = nil
        // A pending booking must still be verified, even if the switch was toggled.
        defaults.set(true, forKey: "automatic")
        holdUntil = Date().addingTimeInterval(25)
        render()
        refresh()
    }

    @objc private func toggleNotifications() {
        if defaults.bool(forKey: "notifications") {
            defaults.set(false, forKey: "notifications")
            render()
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in
                self.defaults.set(granted, forKey: "notifications")
                if !granted {
                    let alert = NSAlert()
                    alert.messageText = "未开启通知"
                    alert.informativeText = "可在「系统设置 → 通知 → ALDI TALK 流量」里允许通知，然后再勾选此项。"
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
                self.render()
            }
        }
    }

    private func notify(_ title: String, _ text: String, id: String) {
        guard defaults.bool(forKey: "notifications") else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = text
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await showPortal()
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
         willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }

    @objc private func toggleStartup() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更改登录时启动"
            alert.informativeText = "请在「系统设置 → 通用 → 登录项与扩展」中检查。"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        render()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func willSleep() {
        sleeping = true
        autoBusy = false
        invalidateWork()
        web.stopLoading()
    }

    @objc private func didWake() {
        sleeping = false
        scheduleNext(2)
    }

    @objc private func hidePortal() {
        window.orderOut(nil)
        render()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hidePortal()
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPortal()
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = action.request.url
        if fixture != nil && webView === web && (url == nil || url?.absoluteString == "about:blank") {
            decisionHandler(.allow)
            return
        }
        if action.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
            return
        }
        guard let url, url.scheme == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil, let host = url.host, trustedHosts.contains(host) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           url.scheme == "https", let host = url.host, trustedHosts.contains(host) {
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === web else { return }
        if pendingNavigation !== navigation {
            if autoBusy {
                if verification == nil { stopAuto("官网页面发生跳转，自动续已暂停") }
                else { autoBusy = false }
            }
            invalidateWork()
            pendingNavigation = navigation
        }
        render()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView !== web {
            if let url = webView.url, let host = url.host {
                window.title = "ALDI TALK · \(host)"
                if host == portal.host, url.path.hasPrefix("/portal/auth/"), state == "login" {
                    refresh()
                }
            }
            return
        }
        guard pendingNavigation === navigation else { return }
        poll(epoch)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if webView === web, pendingNavigation === navigation {
            deadline?.invalidate()
            retrySlowly("连接官网失败，稍后重试")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        invalidateWork()
        retrySlowly("官网页面已停止，稍后重试")
    }

    private func finishAutomaticTest(_ value: Reading) {
        web.evaluateJavaScript("window.bookingClicks") { [self] clicks, _ in
            let passed = (clicks as? Int) == 1 && value.display == "1.3 GB" &&
                verification == nil && defaults.object(forKey: "lastRenewal") is Date
            if let testSuite { defaults.removePersistentDomain(forName: testSuite) }
            if passed {
                print("PASS: the background monitor autonomously clicked once, verified 302 MB → 1.3 GB, and cleared the booking lock.")
                exit(0)
            }
            fputs("FAIL: automatic booking state or click count did not match\n", stderr)
            exit(1)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate: any NSApplicationDelegate
    if CommandLine.arguments.contains("--self-test-automation") {
        delegate = Monitor(fixture: automaticFixture)
    } else if CommandLine.arguments.contains("--self-test") {
        delegate = PortalTest()
    } else {
        delegate = Monitor()
    }
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
