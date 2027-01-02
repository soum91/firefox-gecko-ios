// Appended to firefox-ios/Client/TabManagement/TabWebView.swift by
// option2/tools/apply_client_overlay.py. Imports below are moved to the top of
// TabWebView.swift by the overlay; they are here so this file parses on its own.
import Foundation
import UIKit
import WebKit
import Shared
@preconcurrency import GeckoView

// MARK: - Gecko-rendered Firefox tabs

/// Renders one Firefox tab with a Reynard Gecko session.
///
/// Firefox 159's browser is written against `WKWebView`: the browser view
/// controller observes `URL`, `title`, `estimatedProgress`, `loading`,
/// `canGoBack`, `canGoForward` and `hasOnlySecureContent` through KVO and
/// receives `WKNavigationDelegate` callbacks. `TabWebView` keeps that contract:
/// in Gecko mode it hosts a `GeckoView` over its (unused) WebKit content,
/// overrides those properties with Gecko's state, sends the same KVO change
/// notifications, and drives Firefox's real navigation delegate methods from
/// Gecko events. Firefox's toolbar, tab tray, history and session code keep
/// working unchanged.
///
/// Not yet bridged (WebKit-only Firefox features stay inert in Gecko tabs):
/// JavaScript user scripts (reader mode, page metadata, password autofill,
/// find in page), the back/forward history menu, tab thumbnails, toolbar
/// hide-on-scroll and pull to refresh, and Firefox's link context menu.
/// Pages themselves render, navigate, go back/forward, reload and
/// restore with Gecko.
@MainActor
final class GeckoTabEngine {
    static var isEnabled: Bool { GeckoFirefoxBootstrap.isGeckoRunning }

    /// Session ID an add-on asked for with tabs.create; used by the next tab.
    static var pendingWindowID: String?

    /// Prefix that marks session data written by Gecko, so WebKit session data
    /// saved before switching engines is ignored instead of misread.
    private static let interactionStatePrefix = "GECKO1:"

    private weak var host: TabWebView?
    private let isPrivate: Bool
    private let bridge = GeckoTabDelegateBridge()
    private let geckoView = GeckoView(frame: .zero)
    private(set) var session: GeckoSession

    private(set) var currentURL: URL?
    private(set) var currentTitle: String?
    private(set) var progress: Double = 0
    private(set) var loading = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isSecure = false
    private var sessionState: GeckoSessionState?
    private var requestedURL: URL?
    private var deferredRestore: GeckoSessionState?
    private var isClosed = false
    private var isVisible = false
    private weak var surfaceContainer: UIView?
    private let failureLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private var hasPainted = false
    private var isMounted = false
    private var pendingBypassCache = false
    private var watchdog: Task<Void, Never>?
    private var recoveryAttempts = 0
    private var navigationGeneration = 0
    private var isShowingInternalPage = false
    private var hasStartedNavigation = false
    private var committedNavigation = false
    private var loadFailed = false
    private var foregroundObserver: NSObjectProtocol?

    init(host: TabWebView, isPrivate: Bool) {
        self.host = host
        self.isPrivate = isPrivate
        session = GeckoSession(settings: Self.sessionSettings(for: nil, isPrivate: isPrivate), isPrivateMode: isPrivate)
        bridge.engine = self
        attachDelegates()
        GeckoAddonManager.shared.start()
        GeckoTimbreButton.shared.update()
        let pendingSessionOpenID = Self.pendingWindowID
        Self.pendingWindowID = nil
        // Open only when the initial URL/restore state and Firefox's observers
        // are ready. Add-on-created windows must be adopted immediately.
        if let windowID = pendingSessionOpenID {
            openSession(windowID: windowID)
        }
        // Gecko must not be a descendant of WKWebView: WebKit owns its view
        // hierarchy, and Firefox can hide/reparent that hierarchy independently.
        // The native web content controller mounts the selected Gecko surface.
        geckoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        geckoView.backgroundColor = .systemBackground
        failureLabel.text = "This page did not render."
        failureLabel.textAlignment = .center
        failureLabel.numberOfLines = 0
        failureLabel.textColor = .secondaryLabel
        failureLabel.isHidden = true
        retryButton.setTitle("Retry", for: .normal)
        retryButton.isHidden = true
        retryButton.addAction(UIAction { [weak self] _ in
            self?.reload(bypassCache: true)
        }, for: .touchUpInside)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                self.updateActivation()
                self.layoutSurface()
                if self.isVisible {
                    self.startPendingNavigation()
                    if !self.loadFailed && !self.hasPainted && self.requestedURL != nil { self.armWatchdog() }
                }
            }
        }
    }

    private func attachDelegates() {
        session.progressDelegate = bridge
        session.navigationDelegate = bridge
        session.contentDelegate = bridge
    }

    private func openSession(windowID: String? = nil) {
        guard !isClosed, !session.isOpen() else { return }
        session.open(windowId: windowID)
        if isMounted { geckoView.session = session }
    }

    func mount(in container: UIView) {
        guard !isClosed else { return }
        if surfaceContainer !== container {
            unmount()
            surfaceContainer = container
            container.addSubview(geckoView)
            container.addSubview(failureLabel)
            container.addSubview(retryButton)
        }
        isMounted = true
        isVisible = true
        geckoView.isHidden = isShowingInternalPage
        layoutSurface()
        updateActivation()
        scheduleSurfaceNavigation()
        if !loadFailed && !hasPainted && requestedURL != nil && hasStartedNavigation && watchdog == nil { armWatchdog() }
    }

    private func scheduleSurfaceNavigation() {
        DispatchQueue.main.async { [weak self] in self?.startPendingNavigation() }
    }

    func unmount() {
        isMounted = false
        isVisible = false
        watchdog?.cancel()
        watchdog = nil
        geckoView.session = nil
        geckoView.removeFromSuperview()
        failureLabel.removeFromSuperview()
        retryButton.removeFromSuperview()
        surfaceContainer = nil
        updateActivation()
    }

    func layoutSurface() {
        guard let container = surfaceContainer, !isClosed else { return }
        if geckoView.frame != container.bounds { geckoView.frame = container.bounds }
        container.bringSubviewToFront(geckoView)
        container.bringSubviewToFront(failureLabel)
        container.bringSubviewToFront(retryButton)
        failureLabel.frame = CGRect(x: 24, y: max(0, container.bounds.midY - 60),
                                    width: max(0, container.bounds.width - 48), height: 48)
        retryButton.frame = CGRect(x: 24, y: container.bounds.midY, 
                                   width: max(0, container.bounds.width - 48), height: 48)
        if session.isOpen() && (geckoView.session !== session || geckoView.subviews.isEmpty) {
            geckoView.session = session
        }
    }

    func surfaceDidLayout() {
        layoutSurface()
        if requestedURL != nil && !hasStartedNavigation { scheduleSurfaceNavigation() }
        if !loadFailed && isMounted && isVisible && surfaceContainer?.window != nil && session.isOpen() && !hasPainted && requestedURL != nil && watchdog == nil {
            updateActivation()
            armWatchdog()
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        watchdog?.cancel()
        unmount()
        session.close()
    }

    // MARK: Commands from Firefox

    func load(_ url: URL?, bypassCache: Bool = false) {
        guard let url, !isClosed else { return }
        deferredRestore = nil
        pendingBypassCache = bypassCache
        recoveryAttempts = 0
        navigationGeneration += 1
        if InternalURL.isValid(url: url) {
            showFirefoxInternalPage(url)
            return
        }
        isShowingInternalPage = false
        requestedURL = url
        hasStartedNavigation = false
        committedNavigation = false
        hasPainted = false
        failureLabel.isHidden = true
        retryButton.isHidden = true
        geckoView.isHidden = false
        // Do not set currentURL until Gecko commits: the displayed origin
        // must never claim to be a page that has not actually loaded.
        change("loading") { loading = true }
        change("estimatedProgress") { progress = 0.1 }
        loadFailed = false
        // Mount the selected tab before sending the navigation to Gecko.
        // Background tabs keep their pending URL until selected.
        if let host, let browser = host.navigationDelegate as? BrowserViewController {
            DispatchQueue.main.async { [weak host, weak browser] in
                guard let host else { return }
                browser?.prepareGeckoNavigation(host)
            }
        }
        scheduleSurfaceNavigation()
    }

    private func startPendingNavigation(bypassCache: Bool = false) {
        guard !isClosed, !loadFailed, isVisible, isMounted, !isShowingInternalPage, surfaceContainer?.window != nil,
              geckoView.bounds.width > 0, geckoView.bounds.height > 0,
              let url = requestedURL, !hasStartedNavigation else { return }
        hasStartedNavigation = true
        applySettings(for: url)
        openSession()
        layoutSurface()
        updateActivation()
        if let state = deferredRestore {
            deferredRestore = nil
            session.restoreState(state)
        } else {
            session.load(url.absoluteString, flags: (bypassCache || pendingBypassCache) ? GeckoSessionLoadFlags.bypassCache : GeckoSessionLoadFlags.none)
        }
        pendingBypassCache = false
        armWatchdog()
    }

    func goBack() {
        guard session.isOpen() else { return }
        session.goBack()
    }
    func goForward() {
        guard session.isOpen() else { return }
        session.goForward()
    }
    func reload(bypassCache: Bool) {
        if isShowingInternalPage, let currentURL {
            showFirefoxInternalPage(currentURL)
            return
        }
        if (loading || loadFailed || !hasPainted), let url = requestedURL ?? currentURL {
            load(url, bypassCache: bypassCache)
        } else if session.isOpen(), let url = currentURL, url.absoluteString != "about:blank" {
            requestedURL = url
            recoveryAttempts = 0
            navigationGeneration += 1
            committedNavigation = false
            hasPainted = false
            applySettings(for: url)
            updateActivation()
            session.reload(flags: bypassCache ? GeckoSessionLoadFlags.bypassCache : GeckoSessionLoadFlags.none)
            armWatchdog()
        } else if let url = requestedURL ?? currentURL {
            load(url, bypassCache: bypassCache)
        }
    }
    func stopLoading() {
        watchdog?.cancel()
        navigationGeneration += 1
        requestedURL = nil
        deferredRestore = nil
        if session.isOpen() { session.stop() }
        change("loading") { loading = false }
        change("estimatedProgress") { progress = 1 }
        updateActivation()
    }

    private func updateActivation() {
        guard session.isOpen() else { return }
        let active = isVisible && isMounted && surfaceContainer?.window != nil && !isShowingInternalPage
            && UIApplication.shared.applicationState != .background
        session.setActive(active)
        session.setAddonTabActive(isVisible)
        session.setFocused(active)
    }

    var hasPendingWebNavigation: Bool { requestedURL != nil && !isShowingInternalPage }

    var interactionState: Data? {
        guard !isShowingInternalPage,
              let state = deferredRestore ?? sessionState,
              let serialized = state.serializedString() else { return nil }
        return Data((Self.interactionStatePrefix + serialized).utf8)
    }

    @discardableResult
    func restore(interactionState data: Data, expectedURL: URL? = nil) -> Bool {
        guard !isClosed, let text = String(data: data, encoding: .utf8),
              text.hasPrefix(Self.interactionStatePrefix),
              let state = GeckoSessionState(serializedString: String(text.dropFirst(Self.interactionStatePrefix.count))),
              let index = state.currentHistoryIndex, state.history.indices.contains(index),
              let url = URL(string: state.history[index].url),
              url.absoluteString != "about:blank",
              !InternalURL.isValid(url: url),
              expectedURL == nil || expectedURL == url else {
            return false
        }
        navigationGeneration += 1
        recoveryAttempts = 0
        isShowingInternalPage = false
        requestedURL = url
        sessionState = state
        deferredRestore = state
        hasStartedNavigation = false
        committedNavigation = false
        hasPainted = false
        change("title") { currentTitle = state.history[index].title }
        change("loading") { loading = true }
        change("estimatedProgress") { progress = 0.1 }
        geckoView.isHidden = false
        loadFailed = false
        if let host, let browser = host.navigationDelegate as? BrowserViewController {
            DispatchQueue.main.async { [weak host, weak browser] in
                guard let host else { return }
                browser?.prepareGeckoNavigation(host)
            }
        }
        scheduleSurfaceNavigation()
        return true
    }

    // A single bounded recovery for a session that never even commits a page.
    // Never retry a page that is merely slow after committing, or a stopped load.
    private func armWatchdog() {
        watchdog?.cancel()
        let generation = navigationGeneration
        watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled, let self,
                  self.navigationGeneration == generation, self.isVisible, self.isMounted,
                  !self.hasPainted,
                  UIApplication.shared.applicationState == .active else { return }
            self.recoverFromContentProcessLoss()
        }
    }

    /// Firefox renders its own pages (home, error, session restore) from
    /// `internal://` URLs through a WebKit scheme handler that Gecko does not
    /// have. Its home screen is native UI shown when the tab URL is the
    /// internal home URL, so record the URL and complete a navigation for
    /// Firefox without handing it to Gecko.
    private func showFirefoxInternalPage(_ url: URL) {
        guard let host else { return }
        isShowingInternalPage = true
        requestedURL = nil
        sessionState = nil
        watchdog?.cancel()
        if session.isOpen() { session.stop() }
        geckoView.isHidden = true
        failureLabel.isHidden = true
        retryButton.isHidden = true
        updateActivation()
        host.navigationDelegate?.webView?(host, didStartProvisionalNavigation: nil)
        change("URL") { currentURL = url }
        change("title") { currentTitle = nil }
        change("hasOnlySecureContent") { isSecure = true }
        host.navigationDelegate?.webView?(host, didCommit: nil)
        change("estimatedProgress") { progress = 1 }
        change("loading") { loading = false }
        host.navigationDelegate?.webView?(host, didFinish: nil)
    }

    // MARK: Events from Gecko

    fileprivate func pageStarted(_ urlString: String) {
        guard let host, !isClosed, !isShowingInternalPage,
              let url = URL(string: urlString),
              url.absoluteString != "about:blank" || requestedURL?.absoluteString == "about:blank" else { return }
        // Updating settings must not issue a second navigation inside pageStart:
        // it cancels the original request, races redirects and emits blank loads.
        applySettings(for: url)
        requestedURL = url
        committedNavigation = false
        hasPainted = false
        change("loading") { loading = true }
        change("estimatedProgress") { progress = 0.1 }
        host.navigationDelegate?.webView?(host, didStartProvisionalNavigation: nil)
        armWatchdog()
    }

    fileprivate func locationChanged(_ urlString: String?) {
        guard let host, !isClosed, !isShowingInternalPage,
              let urlString, let url = URL(string: urlString) else { return }
        // Gecko emits an initial about:blank when its window opens. It is not
        // a commit for the actual requested navigation or restored history.
        if url.absoluteString == "about:blank", requestedURL?.absoluteString != "about:blank" { return }
        if InternalURL.isValid(url: url) { return }
        committedNavigation = true
        if currentURL != url { change("title") { currentTitle = nil } }
        change("URL") { currentURL = url }
        change("hasOnlySecureContent") { isSecure = url.scheme?.lowercased() == "https" }
        geckoView.isHidden = false
        layoutSurface()
        host.navigationDelegate?.webView?(host, didCommit: nil)
    }

    fileprivate func progressChanged(_ percent: Int) {
        guard !isShowingInternalPage, loading else { return }
        change("estimatedProgress") { progress = max(progress, min(0.99, Double(percent) / 100)) }
    }

    /// A completed Gecko error page is still rendered by Gecko. Do not
    /// synthesize Firefox's WebKit error URL or replace a real URL with blank.
    fileprivate func pageStopped(success: Bool) {
        guard let host, !isShowingInternalPage, loading else { return }
        if !committedNavigation, requestedURL?.absoluteString != "about:blank" {
            // Ignore startup about:blank's successful stop; the real load
            // either commits, reports failure, or hits the bounded watchdog.
            return
        }
        // A location/stop event is not evidence that pixels reached UIKit.
        // Keep the watchdog armed until Gecko reports an actual paint.
        if hasPainted || requestedURL?.absoluteString == "about:blank" {
            watchdog?.cancel()
            watchdog = nil
            requestedURL = nil
        }
        change("estimatedProgress") { progress = 1 }
        change("loading") { loading = false }
        updateActivation()
        host.navigationDelegate?.webView?(host, didFinish: nil)
    }

    fileprivate func didPaint() {
        guard isMounted, isVisible, !isShowingInternalPage, committedNavigation else { return }
        hasPainted = true
        watchdog?.cancel()
        recoveryAttempts = 0
        if !loading { requestedURL = nil }
        failureLabel.isHidden = true
        retryButton.isHidden = true
        layoutSurface()
    }

    fileprivate func titleChanged(_ title: String) {
        guard !isShowingInternalPage, committedNavigation else { return }
        change("title") { currentTitle = title.isEmpty ? nil : title }
    }

    fileprivate func canGoBackChanged(_ value: Bool) {
        change("canGoBack") { canGoBack = value }
    }

    fileprivate func canGoForwardChanged(_ value: Bool) {
        change("canGoForward") { canGoForward = value }
    }

    fileprivate func sessionStateChanged(_ state: GeckoSessionState) {
        guard !isShowingInternalPage, !state.isEmpty,
              let index = state.currentHistoryIndex, state.history.indices.contains(index),
              let url = URL(string: state.history[index].url),
              url.absoluteString != "about:blank",
              url == currentURL || url == requestedURL else { return }
        sessionState = GeckoSessionState(copying: state)
    }

    /// Opened-in-new-window links load in this tab for now.
    fileprivate func openInThisTab(_ uri: String) {
        if let url = URL(string: uri) { load(url) }
    }

    /// Firefox's download prompt; `decide` tells Gecko whether to keep streaming.
    fileprivate func offerDownload(_ response: ExternalResponseInfo, decide: @escaping (Bool) -> Void) {
        if GeckoAddonPackageDownloads.isAddonPackage(response) {
            GeckoAddonPackageDownloads.shared.add(response.localFilePath)
            decide(true)
            return
        }
        guard let host, let browser = host.navigationDelegate as? BrowserViewController else {
            decide(false)
            return
        }
        browser.presentGeckoDownload(response, isPrivate: isPrivate, from: host, decide: decide)
    }

    /// A crashed or killed content process leaves the session unusable:
    /// reopen it and reload the page the tab was showing.
    fileprivate func recoverFromContentProcessLoss() {
        guard !isClosed, !isShowingInternalPage else { return }
        watchdog?.cancel()
        watchdog = nil
        let url = requestedURL ?? currentURL
        guard recoveryAttempts < 1, let url, url.absoluteString != "about:blank" else {
            loadFailed = true
            hasPainted = false
            change("loading") { loading = false }
            change("estimatedProgress") { progress = 1 }
            // Keep the last committed origin; the user can retry with Reload.
            // Retire the failed process so an explicit reload opens a fresh one.
            geckoView.session = nil
            session.close()
            session = GeckoSession(settings: Self.sessionSettings(for: url, isPrivate: isPrivate), isPrivateMode: isPrivate)
            if let url { requestedURL = url }
            attachDelegates()
            hasStartedNavigation = true // explicit Retry is required after the bounded attempt
            geckoView.isHidden = false
            failureLabel.isHidden = false
            retryButton.isHidden = false
            return
        }
        recoveryAttempts += 1
        navigationGeneration += 1
        let old = session
        geckoView.session = nil
        session = GeckoSession(settings: Self.sessionSettings(for: url, isPrivate: isPrivate), isPrivateMode: isPrivate)
        attachDelegates()
        old.close()
        requestedURL = url
        deferredRestore = nil
        hasStartedNavigation = false
        committedNavigation = false
        hasPainted = false
        change("loading") { loading = true }
        change("estimatedProgress") { progress = 0.1 }
        scheduleSurfaceNavigation()
    }

    // MARK: User agent

    /// Reynard's defaults: Gecko on iOS presents itself as Firefox for Android
    /// (sites, and addons.mozilla.org in particular, do not expect Gecko on
    /// iOS); Google gets a Chrome-style Android UA; Firefox's Request Desktop
    /// Site list switches a site to the desktop Firefox UA.
    static func sessionSettings(for url: URL?, isPrivate: Bool) -> GeckoSessionSettings {
        let host = url?.host?.lowercased() ?? ""
        // AMO must see desktop Firefox to offer desktop WebExtensions.
        // The downloaded signed XPI is handed to the same Gecko add-on runtime
        // as the Reynard shell.
        let forcesAMODesktop = host == "addons.mozilla.org" || host.hasSuffix(".addons.mozilla.org")
        let forcesMobile = url?.scheme?.lowercased() == "moz-extension"
        let desktop = !forcesMobile && (forcesAMODesktop ||
            (url.map { Tab.ChangeUserAgent.contains(url: $0, isPrivate: isPrivate) } ?? false))
        let gecko = GeckoRuntime.version.split(whereSeparator: { !$0.isNumber }).first.map(String.init) ?? "0"
        let userAgent: String
        if desktop {
            userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:\(gecko).0) Gecko/20100101 Firefox/\(gecko).0"
        } else if host.split(separator: ".").contains("google") {
            let chrome = (Int(gecko) ?? 0) + 4
            userAgent = "Mozilla/5.0 (Linux; Android 15; Nexus 5 Build/MRA58N) FxQuantum/\(gecko).0 AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome).0.0.0 Mobile Safari/537.36"
        } else {
            userAgent = "Mozilla/5.0 (Android 15; Mobile; rv:\(gecko).0) Gecko/\(gecko).0 Firefox/\(gecko).0"
        }
        let platform = desktop ? "Intel Mac OS X 10.15" : "Linux armv81"
        let mode = desktop ? 1 : 0
        let languages = Locale.preferredLanguages.isEmpty ? ["en"] : Locale.preferredLanguages
        return GeckoSessionSettings(
            websiteMode: WebsiteModeSetting(
                userAgentOverride: userAgent,
                platformOverride: platform,
                appVersionOverride: desktop ? "5.0 (Macintosh)" : "5.0 (Android 15)",
                oscpuOverride: platform,
                buildIDOverride: nil,
                userAgentMode: mode,
                viewportMode: mode),
            pageZoom: .default,
            language: LanguageSetting(codes: languages))
    }

    /// Returns whether the session's settings changed.
    @discardableResult
    private func applySettings(for url: URL) -> Bool {
        let settings = Self.sessionSettings(for: url, isPrivate: isPrivate)
        guard settings != session.settings else { return false }
        session.updateSettings(settings)
        return true
    }

    // MARK: KVO

    /// Sends the same change notifications WebKit sends for these keys, so
    /// Firefox's observers read the new value through TabWebView's overrides.
    private func change(_ key: String, _ update: () -> Void) {
        host?.willChangeValue(forKey: key)
        update()
        host?.didChangeValue(forKey: key)
    }
}

/// Receives Gecko's callbacks, which are not main-actor isolated, and applies
/// them to the tab's engine on the main actor.
final class GeckoTabDelegateBridge: ProgressDelegate, NavigationDelegate, ContentDelegate, @unchecked Sendable {
    weak var engine: GeckoTabEngine?

    private func onMain(session: GeckoSession, _ work: @escaping @MainActor (GeckoTabEngine) -> Void) {
        let sessionID = ObjectIdentifier(session)
        let apply: @MainActor () -> Void = { [weak self] in
            guard let engine = self?.engine, ObjectIdentifier(engine.session) == sessionID else { return }
            work(engine)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { apply() }
        } else {
            Task { @MainActor in apply() }
        }
    }

    // ProgressDelegate
    func onPageStart(session: GeckoSession, url: String) {
        onMain(session: session) { $0.pageStarted(url) }
    }

    func onPageStop(session: GeckoSession, success: Bool) {
        onMain(session: session) { $0.pageStopped(success: success) }
    }

    func onProgressChange(session: GeckoSession, progress: Int) {
        onMain(session: session) { $0.progressChanged(progress) }
    }

    func onSessionStateChange(session: GeckoSession, sessionState: GeckoSessionState) {
        let snapshot = GeckoSessionState(copying: sessionState)
        onMain(session: session) { $0.sessionStateChanged(snapshot) }
    }

    // NavigationDelegate
    func onLocationChange(session: GeckoSession, url: String?, permissions: [ContentPermission]) {
        onMain(session: session) { $0.locationChanged(url) }
    }

    func onCanGoBack(session: GeckoSession, canGoBack: Bool) {
        onMain(session: session) { $0.canGoBackChanged(canGoBack) }
    }

    func onCanGoForward(session: GeckoSession, canGoForward: Bool) {
        onMain(session: session) { $0.canGoForwardChanged(canGoForward) }
    }

    /// Web schemes stay in Gecko; anything else (tel:, mailto:, App Store and
    /// app links) is handed to iOS, as Firefox does for WebKit tabs.
    func onLoadRequest(session: GeckoSession, request: LoadRequest) async -> AllowOrDeny {
        let webSchemes: Set<String> = [
            "http", "https", "about", "data", "blob", "file", "javascript",
            "moz-extension", "resource", "chrome", "view-source",
        ]
        guard let url = URL(string: request.uri),
              let scheme = url.scheme?.lowercased(),
              !webSchemes.contains(scheme) else {
            return .allow
        }
        if scheme == "fetchdock" {
            if request.hasUserGesture || request.isUserInitiatedNavigation {
                let uri = request.uri
                await MainActor.run { GeckoAddonManager.startFetchDockDownload(uri) }
            }
            return .deny
        }
        await MainActor.run {
            UIApplication.shared.open(url)
        }
        return .deny
    }

    func onNewSession(session: GeckoSession, uri: String, windowId: String, target: LoadRequestTarget) async -> GeckoSession? {
        onMain(session: session) { $0.openInThisTab(uri) }
        return nil
    }

    // ContentDelegate
    func onTitleChange(session: GeckoSession, title: String) {
        onMain(session: session) { $0.titleChanged(title) }
    }

    func onFirstComposite(session: GeckoSession) {
        onMain(session: session) { $0.didPaint() }
    }

    func onFirstContentfulPaint(session: GeckoSession) {
        onMain(session: session) { $0.didPaint() }
    }

    func onCrash(session: GeckoSession) {
        onMain(session: session) { $0.recoverFromContentProcessLoss() }
    }

    func onKill(session: GeckoSession) {
        onMain(session: session) { $0.recoverFromContentProcessLoss() }
    }

    func onExternalResponse(session: GeckoSession, response: ExternalResponseInfo) async -> Bool {
        let sessionID = ObjectIdentifier(session)
        return await withCheckedContinuation { continuation in
            Task { @MainActor [weak self] in
                guard let engine = self?.engine, ObjectIdentifier(engine.session) == sessionID else {
                    continuation.resume(returning: false)
                    return
                }
                engine.offerDownload(response) { continuation.resume(returning: $0) }
            }
        }
    }

    func onExternalResponseProgress(session: GeckoSession, localFilePath: String, bytesReceived: Int64) -> Bool {
        if GeckoAddonPackageDownloads.shared.contains(localFilePath) { return true }
        return GeckoStreamRegistry.shared.download(at: localFilePath)?.received(totalBytes: bytesReceived) ?? false
    }

    func onExternalResponseComplete(session: GeckoSession, localFilePath: String, succeeded: Bool) {
        if GeckoAddonPackageDownloads.shared.remove(localFilePath) {
            Task { @MainActor in GeckoAddonManager.shared.installPackage(at: localFilePath, succeeded: succeeded) }
            return
        }
        guard let download = GeckoStreamRegistry.shared.remove(localFilePath) else { return }
        Task { @MainActor in download.complete(succeeded: succeeded) }
    }
}
