//
//  WebViewComponents.swift
//  EnterSpace
//
//  Cross-platform in-app browser with rclone auth and Eruda dev console
//

import SwiftUI
import WebKit
import OSLog
import MediaStream

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - WebViewContainer

struct WebViewContainer: View {
    let webUsername: String
    let webPassword: String
    let shouldRestoreURL: Bool
    let onManualDismiss: () -> Void

    #if os(iOS)
    @StateObject private var bookmarkManager = BookmarkManager.shared
    @State private var bookmarkURLs: [URL] = []
    #endif
    @State private var savedWebViewURL: String?
    @State private var webViewURL: URL?

    private var credentials: (username: String, password: String) {
        if !webUsername.isEmpty && !webPassword.isEmpty {
            return (webUsername, webPassword)
        } else {
            return (defaultUser, Rclone.getInstance().sharedPassword)
        }
    }

    var body: some View {
        Group {
            if let url = webViewURL {
                WebView(
                    url: url,
                    savedURL: shouldRestoreURL ? savedWebViewURL : nil,
                    onDismiss: {
                        #if os(iOS)
                        stopAccessingBookmarkResources()
                        #endif
                        onManualDismiss()
                    },
                    onURLChange: { newURL in
                        savedWebViewURL = newURL
                        UserDefaults.standard.set(newURL, forKey: "SavedWebViewURL")
                    }
                )
                .onAppear {
                    #if os(iOS)
                    startAccessingBookmarkResources()
                    #endif
                    savedWebViewURL = shouldRestoreURL ? UserDefaults.standard.string(forKey: "SavedWebViewURL") : nil
                }
            } else {
                ProgressView("Loading...")
                    .onAppear {
                        Task {
                            let rcUrl = await Rclone.getInstance().getRcUrl()
                            await MainActor.run {
                                webViewURL = rcUrl
                            }
                        }
                    }
            }
        }
    }

    #if os(iOS)
    private func startAccessingBookmarkResources() {
        stopAccessingBookmarkResources()

        for bookmark in bookmarkManager.bookmarks {
            if let resolvedURL = bookmark.resolveURL() {
                if resolvedURL.startAccessingSecurityScopedResource() {
                    bookmarkURLs.append(resolvedURL)
                }
            }
        }
    }

    private func stopAccessingBookmarkResources() {
        for url in bookmarkURLs {
            url.stopAccessingSecurityScopedResource()
        }
        bookmarkURLs.removeAll()
    }
    #endif
}

// MARK: - WebView (Cross-Platform)

struct WebView: View {
    let url: URL
    let savedURL: String?
    let onDismiss: (() -> Void)?
    let onURLChange: ((String) -> Void)?
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var isLoading = false
    @State private var webView: WKWebView?
    @State private var isErudaVisible = false
    @State private var shouldAutoShowEruda = false
    // Dev console (Eruda overlay + Safari Web Inspector) is gated on the
    // user-facing Developer Mode toggle instead of #if DEBUG so users who want
    // it in Release builds can opt in. Safari inspector attaches at webview
    // creation — toggling after opening the browser only refreshes the Eruda
    // button; reopen the browser to get Web Inspector.
    @State private var devConsoleEnabled = SharedData.previewModeEnabled
    /// Snapshot-analysis sensitive-content gate for this browser session.
    @StateObject private var sensitiveGate = BrowserSensitiveGate()
    @Environment(\.dismiss) private var dismiss

    #if os(iOS)
    @State private var isKeyboardVisible = false
    @State private var keyboardShowToken: NSObjectProtocol?
    @State private var keyboardHideToken: NSObjectProtocol?
    #endif

    init(url: URL, savedURL: String? = nil, onDismiss: (() -> Void)? = nil, onURLChange: ((String) -> Void)? = nil) {
        self.url = url
        self.savedURL = savedURL
        self.onDismiss = onDismiss
        self.onURLChange = onURLChange
    }

    var body: some View {
        Group {
            #if os(iOS)
            iOSBody
            #else
            macOSBody
            #endif
        }
    }

    // MARK: - macOS Layout

    #if os(macOS)
    private var macOSBody: some View {
        VStack(spacing: 0) {
            InAppWebViewRepresentable(
                url: url,
                savedURL: savedURL,
                canGoBack: $canGoBack,
                canGoForward: $canGoForward,
                isLoading: $isLoading,
                webView: $webView,
                onURLChange: onURLChange,
                onPageStarted: { sensitiveGate.navigationStarted() },
                onPageFinished: { sensitiveGate.pageDidFinish($0) }
            )
            .overlay { BrowserSensitiveShieldOverlay(gate: sensitiveGate) }

            // Bottom toolbar
            HStack(spacing: 12) {
                Button(action: { webView?.goBack() }) {
                    Image(systemName: "chevron.left")
                }
                .disabled(!canGoBack)

                Button(action: { webView?.goForward() }) {
                    Image(systemName: "chevron.right")
                }
                .disabled(!canGoForward)

                if isLoading {
                    ProgressView()
                        .scaleEffect(0.6)
                        .frame(width: 16, height: 16)
                }

                Spacer()

                if devConsoleEnabled {
                    Button(action: { toggleEruda() }) {
                        Image(systemName: isErudaVisible ? "terminal.fill" : "terminal")
                    }
                    .help("Toggle Developer Console")
                }

                Button(action: { openInDefaultBrowser() }) {
                    Image(systemName: "safari")
                }
                .help("Open in Default Browser")

                Button(action: { reloadWebView() }) {
                    Image(systemName: "arrow.clockwise")
                }

                Button("Done") {
                    // close() handles everything — onDismiss is for the iOS dismiss flow.
                    // Calling both caused double-close which races with animation teardown.
                    InAppBrowserWindowManager.shared.close()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onReceive(NotificationCenter.default.publisher(for: .developerModeChanged)) { _ in
            devConsoleEnabled = SharedData.previewModeEnabled
        }
    }
    #endif

    // MARK: - iOS Layout

    #if os(iOS)
    private var iOSBody: some View {
        // NavigationStack instead of NavigationView (deprecated, and a
        // common cause of zero-sized layout in fullScreenCover on iOS
        // 26). Top-level VStack instead of nested GeometryReaders so the
        // web view + toolbar both get a real frame on the very first
        // pass — the previous nested-Geometry layout sometimes returned
        // zero, leaving the user with a black sheet and no toolbar.
        NavigationStack {
            VStack(spacing: 0) {
                InAppWebViewRepresentable(
                    url: url,
                    savedURL: savedURL,
                    canGoBack: $canGoBack,
                    canGoForward: $canGoForward,
                    isLoading: $isLoading,
                    webView: $webView,
                    onURLChange: onURLChange,
                    onPageStarted: { sensitiveGate.navigationStarted() },
                    onPageFinished: { sensitiveGate.pageDidFinish($0) }
                )
                .overlay { BrowserSensitiveShieldOverlay(gate: sensitiveGate) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Navigation toolbar (kept inline so .glassEffect works
                // independent of the standard nav bar).
                HStack(spacing: 16) {
                    Button(action: { webView?.goBack() }) {
                        Image(systemName: "chevron.left")
                            .font(.body).padding(6)
                            .contentShape(Circle())
                    }
                    .glassEffect(.regular, in: .circle)
                    .disabled(!canGoBack)

                    Button(action: { webView?.goForward() }) {
                        Image(systemName: "chevron.right")
                            .font(.body).padding(6)
                            .contentShape(Circle())
                    }
                    .glassEffect(.regular, in: .circle)
                    .disabled(!canGoForward)

                    Spacer()

                    if isLoading {
                        ProgressView()
                            .scaleEffect(0.7).padding(6)
                            .glassEffect(.regular, in: .circle)
                    }

                    Spacer()

                    if devConsoleEnabled {
                        Button(action: { toggleEruda() }) {
                            Image(systemName: isErudaVisible ? "terminal.fill" : "terminal")
                                .font(.body).padding(6)
                                .contentShape(Circle())
                        }
                        .glassEffect(.regular, in: .circle)
                    }

                    Button(action: { reloadWebView() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.body).padding(6)
                            .contentShape(Circle())
                    }
                    .glassEffect(.regular, in: .circle)

                    Button(action: {
                        if isKeyboardVisible {
                            webView?.endEditing(true)
                        } else {
                            onDismiss?()
                            dismiss()
                        }
                    }) {
                        Text(isKeyboardVisible ? "Hide" : "Done")
                            .fontWeight(.semibold)
                            .font(.subheadline).padding(.horizontal, 12).padding(.vertical, 6)
                            .contentShape(RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .rect(cornerRadius: 24))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
            }
            .navigationBarHidden(true)
            // Backup dismiss path — a swipe-down still works on the
            // standard sheet, but the black-sheet bug also broke that
            // gesture for some users. Toolbar Done is now always
            // visible because the toolbar is at the bottom of the
            // root VStack instead of inside a Geometry that could
            // collapse.
        }
        .onAppear {
            keyboardShowToken = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillShowNotification,
                object: nil,
                queue: .main
            ) { _ in
                isKeyboardVisible = true
            }

            keyboardHideToken = NotificationCenter.default.addObserver(
                forName: UIResponder.keyboardWillHideNotification,
                object: nil,
                queue: .main
            ) { _ in
                isKeyboardVisible = false
            }
        }
        .onDisappear {
            if let token = keyboardShowToken {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = keyboardHideToken {
                NotificationCenter.default.removeObserver(token)
            }
            keyboardShowToken = nil
            keyboardHideToken = nil
            onDismiss?()
        }
        .onReceive(NotificationCenter.default.publisher(for: .developerModeChanged)) { _ in
            devConsoleEnabled = SharedData.previewModeEnabled
        }
    }
    #endif

    // MARK: - Eruda Dev Console
    // Gated at the UI layer on SharedData.previewModeEnabled (Developer Mode).
    // The helpers below are safe to compile unconditionally — they only run
    // when the toggle button (hidden unless dev mode is on) invokes them.

    private static let erudaInjectJS = """
    (function() {
        if (window.eruda && window.eruda._isInit) {
            eruda.show();
        } else {
            var script = document.createElement('script');
            script.src = 'https://cdn.jsdelivr.net/npm/eruda@3.4.0/eruda.min.js';
            script.onload = function() {
                eruda.init();
                eruda.show();
                try { eruda._entryBtn.hide(); } catch(e) {}
            };
            document.head.appendChild(script);
        }
    })();
    """

    private func toggleEruda() {
        guard let webView = webView else { return }

        if isErudaVisible {
            webView.evaluateJavaScript("if(window.eruda){eruda.hide()}")
            isErudaVisible = false
            shouldAutoShowEruda = false
            removeErudaUserScript(from: webView)
        } else {
            webView.evaluateJavaScript(Self.erudaInjectJS)
            isErudaVisible = true
            shouldAutoShowEruda = true
            addErudaUserScript(to: webView)
        }
    }

    private func reloadWebView() {
        guard let webView = webView else { return }
        if isErudaVisible {
            shouldAutoShowEruda = true
            addErudaUserScript(to: webView)
        }
        webView.reload()
    }

    private func addErudaUserScript(to webView: WKWebView) {
        let controller = webView.configuration.userContentController
        removeErudaUserScript(from: webView)
        let script = WKUserScript(
            source: Self.erudaInjectJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        controller.addUserScript(script)
    }

    private func removeErudaUserScript(from webView: WKWebView) {
        let controller = webView.configuration.userContentController
        let existing = controller.userScripts
        controller.removeAllUserScripts()
        for script in existing {
            if script.source != Self.erudaInjectJS {
                controller.addUserScript(script)
            }
        }
    }

    #if os(macOS)
    private func openInDefaultBrowser() {
        guard let currentURL = webView?.url else { return }
        NSWorkspace.shared.open(currentURL)
    }
    #endif
}

// MARK: - Cross-Platform WebView Representable

#if canImport(UIKit)

/// Bridge to a UIKit view controller that owns the WKWebView. The
/// previous UIViewRepresentable + container-view approach kept losing
/// the first paint on iOS — the user had to rotate the device or
/// background the app to force a re-layout. Going through
/// UIViewControllerRepresentable gives WKWebView a real
/// loadView/viewWillAppear/viewDidLayoutSubviews lifecycle, which is
/// the path documented to "just work" with WKWebView in production.
struct InAppWebViewRepresentable: UIViewControllerRepresentable {
    let url: URL
    let savedURL: String?
    @Binding var canGoBack: Bool
    @Binding var canGoForward: Bool
    @Binding var isLoading: Bool
    @Binding var webView: WKWebView?
    let onURLChange: ((String) -> Void)?
    /// Navigation lifecycle taps for the sensitive-content gate. Fired
    /// from the WKNavigationDelegate (which always has the REAL
    /// WKWebView in hand) — the old `.onChange(of: isLoading)` trigger
    /// raced the `webView` @State binding, which was still nil when the
    /// first page finished, so the browser gate never analyzed anything.
    var onPageStarted: (() -> Void)? = nil
    var onPageFinished: ((WKWebView) -> Void)? = nil

    func makeCoordinator() -> InAppBrowserCoordinator {
        InAppBrowserCoordinator(self)
    }

    func makeUIViewController(context: Context) -> WebViewController {
        let vc = WebViewController()
        let webView = InAppBrowserWebViewFactory.createWebView(
            coordinator: context.coordinator
        )
        webView.clipsToBounds = false
        webView.scrollView.clipsToBounds = false
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        if #available(iOS 15.4, *) {
            webView.configuration.preferences.isElementFullscreenEnabled = true
        }
        vc.install(webView: webView)

        let baseURL = url
        let savedURL = savedURL
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            self.webView = webView
        }
        coordinator.hasLoadedInitialURL = false

        // The view controller's viewDidAppear fires the load — by then
        // the WKWebView is in a window, has a non-zero frame, and the
        // render server is ready. This is what fixes the "black sheet
        // until rotation" bug: rotation was forcing
        // viewDidLayoutSubviews on the controller, which gave WKWebView
        // its first usable layout.
        let request = InAppBrowserWebViewFactory.buildInitialRequest(
            baseURL: baseURL, savedURL: savedURL
        )
        vc.pendingLoad = { [weak webView] in
            guard let webView else { return }
            if let r = request {
                webView.load(r)
            } else if baseURL.isFileURL {
                webView.loadFileURL(baseURL, allowingReadAccessTo: baseURL.deletingLastPathComponent())
            }
            coordinator.hasLoadedInitialURL = true
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: WebViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: WebViewController, coordinator: InAppBrowserCoordinator) {
        coordinator.isInvalidated = true
        uiViewController.tearDown()
    }
}

/// UIViewController host for the WKWebView. The load is deferred until
/// `viewDidAppear` so the web view is guaranteed to be in the window
/// hierarchy with a real bounds before WKWebView's render server
/// tries to draw. We also do a render-kick on `viewDidLayoutSubviews`
/// for safety on tiny edge cases (split-view resize during transition).
final class WebViewController: UIViewController {
    private(set) var webView: WKWebView?
    var pendingLoad: (() -> Void)?
    private var didFireInitialLoad = false

    func install(webView: WKWebView) {
        self.webView = webView
    }

    func tearDown() {
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
        pendingLoad = nil
    }

    override func loadView() {
        // Use a plain UIView container so SwiftUI's layout system can
        // size us properly; we add the WKWebView as a constrained
        // subview. Setting the WKWebView as the root view directly
        // sometimes confuses SwiftUI's intrinsic size resolver.
        let root = UIView()
        root.backgroundColor = .systemBackground
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let webView else { return }
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didFireInitialLoad, let load = pendingLoad else { return }
        didFireInitialLoad = true
        load()
        // Belt-and-braces render kick. WKWebView can ship a black
        // first paint when presented inside a SwiftUI fullScreenCover
        // — the page loads but the render server's IOSurface never
        // gets allocated until the user rotates the device. This
        // sequence wakes the surface artificially:
        //   1. evaluateJavaScript: wakes the content process so it
        //      reports a real layout size to the render server
        //   2. frame round-trip: forces UIKit to issue a fresh layer
        //      bounds change, which triggers IOSurface reallocation
        // Both run after a tiny delay so they hit AFTER WKWebView
        // has at least started its initial layout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let webView = self.webView else { return }
            webView.evaluateJavaScript("document.documentElement.scrollHeight", completionHandler: nil)
            let original = webView.frame
            var nudged = original
            nudged.size.height = max(1, original.size.height - 1)
            webView.frame = nudged
            webView.frame = original
            webView.setNeedsLayout()
            webView.layoutIfNeeded()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Final safety net: if the load somehow didn't fire from
        // viewDidAppear (UIViewControllerRepresentable hosting can
        // skip lifecycle calls in edge cases), fire it the first
        // time we get a real bounds + window.
        guard !didFireInitialLoad,
              let load = pendingLoad,
              view.bounds.width > 1, view.bounds.height > 1,
              view.window != nil else { return }
        didFireInitialLoad = true
        load()
    }
}

#else

struct InAppWebViewRepresentable: NSViewRepresentable {
    let url: URL
    let savedURL: String?
    @Binding var canGoBack: Bool
    @Binding var canGoForward: Bool
    @Binding var isLoading: Bool
    @Binding var webView: WKWebView?
    let onURLChange: ((String) -> Void)?
    /// Navigation lifecycle taps for the sensitive-content gate — see
    /// the UIKit representable's doc comment.
    var onPageStarted: (() -> Void)? = nil
    var onPageFinished: ((WKWebView) -> Void)? = nil

    func makeCoordinator() -> InAppBrowserCoordinator {
        InAppBrowserCoordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = InAppBrowserWebViewFactory.createWebView(
            coordinator: context.coordinator
        )
        webView.allowsBackForwardNavigationGestures = true

        DispatchQueue.main.async {
            self.webView = webView
        }

        context.coordinator.hasLoadedInitialURL = false
        InAppBrowserWebViewFactory.loadInitialURL(
            in: webView, baseURL: url, savedURL: savedURL
        )
        context.coordinator.hasLoadedInitialURL = true

        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: InAppBrowserCoordinator) {
        // Prevent delegate callbacks from writing to deallocated @Binding properties
        coordinator.isInvalidated = true
        nsView.navigationDelegate = nil
        nsView.stopLoading()
    }
}

#endif

// MARK: - Shared WebView Factory

#if canImport(UIKit)
/// WKWebView subclass that works around two bugs we hit when presenting
/// the in-app browser via SwiftUI `fullScreenCover`:
///
///   1. SwiftUI creates the WKWebView in `makeUIView` BEFORE the view is
///      attached to a window — loading there left the page rendered
///      server-side but unpainted ("black sheet until I background the
///      app"). Solved by deferring the load via `pendingRequest`.
///
///   2. WKWebView's render server occasionally ships a single black
///      frame when it's first laid out during a presentation animation
///      (the fullScreenCover slide-up). The render server needs a
///      "kick" — a frame change after layout is enough. We do that
///      after a short post-attach delay so the kick lands after the
///      cover animation finishes.
final class AttachAwareWKWebView: WKWebView {
    var pendingRequest: URLRequest?
    private var didKick = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }

        // 1. Make sure the view has a real size before we tell WKWebView
        //    to start drawing.
        setNeedsLayout()
        layoutIfNeeded()

        // 2. Fire the queued load. Most pages will paint correctly once
        //    layout settles, but #3 below catches the ones that don't.
        if let req = pendingRequest {
            pendingRequest = nil
            load(req)
        }

        // 3. Render-server kick: wait long enough for the
        //    fullScreenCover animation to finish (~0.4s on iOS 17+),
        //    then nudge the frame by 1pt and back. This forces a fresh
        //    backing store allocation which paints the buffered HTML.
        //    Without it the user has to background+foreground the app
        //    to get the same effect.
        if !didKick {
            didKick = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                guard let self else { return }
                let originalFrame = self.frame
                var nudged = originalFrame
                nudged.size.height += 1
                self.frame = nudged
                self.frame = originalFrame
                self.setNeedsLayout()
                self.layoutIfNeeded()
                self.setNeedsDisplay()
            }
        }
    }
}
#endif

enum InAppBrowserWebViewFactory {

    static func createWebView(coordinator: InAppBrowserCoordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()

        #if canImport(UIKit)
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 15.0, *) {
            configuration.upgradeKnownHostsToHTTPS = false
        }
        #endif

        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences = preferences
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        // Inject video playback fixer (iOS)
        #if canImport(UIKit)
        let videoScript = WKUserScript(
            source: Self.videoPlaybackFixerJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        configuration.userContentController.addUserScript(videoScript)
        #endif

        // iOS uses the AttachAwareWKWebView subclass so the first load
        // is deferred until the view is in the window hierarchy — fixes
        // the "black sheet until backgrounding the app" bug.
        #if canImport(UIKit)
        let webView = AttachAwareWKWebView(frame: .zero, configuration: configuration)
        #else
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #endif
        webView.navigationDelegate = coordinator

        // Enable Safari Web Inspector when the user has Developer Mode turned on.
        // (Captured at creation time — flipping Developer Mode after opening the
        // browser won't retroactively attach; close and reopen to get inspector.)
        if SharedData.previewModeEnabled {
            webView.isInspectable = true
        }

        return webView
    }

    /// Build the URLRequest used by the initial load — extracted from
    /// `loadInitialURL` so the iOS hosting flow can build the request
    /// up-front and fire it later (after the host view has a real
    /// frame). Returns nil for file:// URLs since those use loadFileURL
    /// instead of load(URLRequest).
    static func buildInitialRequest(baseURL: URL, savedURL: String?) -> URLRequest? {
        let targetURL: URL
        if let savedURLString = savedURL, let saved = URL(string: savedURLString),
           saved.host == baseURL.host, saved.scheme == baseURL.scheme, saved.port == baseURL.port {
            targetURL = saved
        } else {
            targetURL = baseURL
        }
        if targetURL.isFileURL { return nil }
        var request = URLRequest(url: targetURL)
        let isLocalhost = targetURL.host == "localhost" || targetURL.host == "127.0.0.1" || targetURL.host == "::1"
        if isLocalhost {
            if let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
               let user = components.user,
               let password = components.password {
                let credentialData = "\(user):\(password)".data(using: .utf8)!
                request.setValue("Basic \(credentialData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            } else {
                let password = Rclone.getInstance().sharedPassword
                if !password.isEmpty {
                    let credentialData = "\(defaultUser):\(password)".data(using: .utf8)!
                    request.setValue("Basic \(credentialData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                }
            }
        }
        return request
    }

    static func loadInitialURL(in webView: WKWebView, baseURL: URL, savedURL: String?) {
        let targetURL: URL
        if let savedURLString = savedURL, let saved = URL(string: savedURLString),
           saved.host == baseURL.host, saved.scheme == baseURL.scheme, saved.port == baseURL.port {
            // Only restore saved URLs that match the base URL's host and scheme
            // to prevent cross-origin hijacking or file:// path traversal
            targetURL = saved
        } else {
            targetURL = baseURL
        }

        var request = URLRequest(url: targetURL)

        // Add rclone auth — only to localhost to avoid leaking credentials to external hosts
        let isLocalhost = targetURL.host == "localhost" || targetURL.host == "127.0.0.1" || targetURL.host == "::1"
        if isLocalhost {
            if let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
               let user = components.user,
               let password = components.password {
                let credentialData = "\(user):\(password)".data(using: .utf8)!
                let base64 = credentialData.base64EncodedString()
                request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
            } else {
                let password = Rclone.getInstance().sharedPassword
                if !password.isEmpty {
                    let credentialData = "\(defaultUser):\(password)".data(using: .utf8)!
                    let base64 = credentialData.base64EncodedString()
                    request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
                }
            }
        }

        // file:// URLs need loadFileURL to grant read access to sibling files (e.g. Ruffle WASM)
        // iOS: if the WKWebView isn't yet in a window, stash the request
        // on the AttachAwareWKWebView subclass — `didMoveToWindow` will
        // fire it once SwiftUI installs the view. Loading before
        // attachment is what produced the black sheet that "fixed"
        // itself only after backgrounding the app.
        #if canImport(UIKit)
        if let attachAware = webView as? AttachAwareWKWebView, attachAware.window == nil {
            if targetURL.isFileURL {
                // loadFileURL needs a real call — there's no equivalent
                // request to queue, so do it directly. WKWebView is
                // tolerant of file URLs even before attach.
                webView.loadFileURL(targetURL, allowingReadAccessTo: targetURL.deletingLastPathComponent())
            } else {
                attachAware.pendingRequest = request
            }
            return
        }
        #endif
        if targetURL.isFileURL {
            webView.loadFileURL(targetURL, allowingReadAccessTo: targetURL.deletingLastPathComponent())
        } else {
            webView.load(request)
        }
    }

    // Video playback fixer JS (unchanged from original)
    static let videoPlaybackFixerJS = """
    (function() {
        function fixVideo(video) {
            if (video.classList.contains('video-js') ||
                video.classList.contains('vjs-tech') ||
                video.hasAttribute('data-vjs-player') ||
                video.closest('.video-js') ||
                video.id.includes('vjs_') ||
                video.parentElement?.classList.contains('video-js')) {
                return;
            }
            if (video.classList.contains('plyr') ||
                video.classList.contains('jwplayer') ||
                video.hasAttribute('data-plyr') ||
                video.hasAttribute('data-jwplayer')) {
                return;
            }
            video.setAttribute('playsinline', '');
            video.setAttribute('webkit-playsinline', '');
            video.setAttribute('controls', '');
            const sources = video.querySelectorAll('source');
            sources.forEach(function(source) {
                const src = source.getAttribute('src');
                if (src && src.startsWith('/')) {
                    const absoluteUrl = window.location.origin + src;
                    source.setAttribute('src', absoluteUrl);
                }
                const type = source.getAttribute('type');
                if (type === 'video/mp4' && src && src.endsWith('.webm')) {
                    source.remove();
                }
            });
            video.load();
        }
        function fixAllVideos() {
            document.querySelectorAll('video').forEach(fixVideo);
        }
        function setupObserver() {
            new MutationObserver(function(mutations) {
                mutations.forEach(function(mutation) {
                    mutation.addedNodes.forEach(function(node) {
                        if (node.nodeType === 1) {
                            if (node.tagName === 'VIDEO') fixVideo(node);
                            else if (node.querySelectorAll) node.querySelectorAll('video').forEach(fixVideo);
                        }
                    });
                    if (mutation.type === 'attributes' && mutation.target.tagName === 'VIDEO') fixVideo(mutation.target);
                });
            }).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src', 'type'] });
        }
        if (document.body) { fixAllVideos(); setupObserver(); }
        else {
            new MutationObserver(function() {
                if (document.body) { this.disconnect(); fixAllVideos(); setupObserver(); }
            }).observe(document.documentElement, { childList: true });
        }
        document.addEventListener('DOMContentLoaded', fixAllVideos);
        window.addEventListener('load', fixAllVideos);
    })();
    """
}

// MARK: - Browser Coordinator

class InAppBrowserCoordinator: NSObject, WKNavigationDelegate {
    let parent: InAppWebViewRepresentable
    var hasLoadedInitialURL = false
    /// Set to true when the view is being torn down to prevent delegate callbacks
    /// from writing to deallocated @Binding properties (crash on macOS window close).
    var isInvalidated = false

    init(_ parent: InAppWebViewRepresentable) {
        self.parent = parent
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !isInvalidated else { return }
        parent.isLoading = true
        parent.onPageStarted?()
        updateNavigationState(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isInvalidated else { return }
        parent.isLoading = false
        // Sensitive-content gate: hand the delegate's webView (never
        // nil, unlike the SwiftUI @State binding) to the snapshot pass.
        parent.onPageFinished?(webView)
        updateNavigationState(webView)
        #if canImport(UIKit)
        // Render-server kick: even after the page finishes loading the
        // WKWebView's first paint is sometimes dropped if the view was
        // sized inside an in-flight presentation animation. The user
        // had to manually rotate the device to force a re-layout. We
        // mimic that here with a microscopic frame nudge — same
        // observable trigger, no user intervention needed.
        DispatchQueue.main.async { [weak webView] in
            guard let webView, let host = webView.superview else { return }
            let original = host.frame
            var nudged = original
            nudged.size.height = max(1, original.size.height - 1)
            host.frame = nudged
            host.frame = original
            webView.setNeedsLayout()
            webView.layoutIfNeeded()
        }
        #endif
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !isInvalidated else { return }
        parent.isLoading = false
        updateNavigationState(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !isInvalidated else { return }
        parent.isLoading = false
        updateNavigationState(webView)
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let host = challenge.protectionSpace.host
        let isLocalhost = host == "localhost" || host == "127.0.0.1" || host == "::1"
        // Server trust: WKWebView would otherwise reject our self-signed cert
        // and refuse to load any RC-served resource. Pinning here is what
        // lets HTML5 video/audio tags work over HTTPS to the loopback RC.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust && isLocalhost {
            if let serverTrust = challenge.protectionSpace.serverTrust,
               CertificateTrustHelper.shouldTrustCertificate(serverTrust: serverTrust, forHost: host) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
                return
            }
        }
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic && isLocalhost {
            let credential = URLCredential(
                user: defaultUser,
                password: Rclone.getInstance().sharedPassword,
                persistence: .forSession
            )
            completionHandler(.useCredential, credential)
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    private func updateNavigationState(_ webView: WKWebView) {
        guard !isInvalidated else { return }
        parent.canGoBack = webView.canGoBack
        parent.canGoForward = webView.canGoForward
        if let currentURL = webView.url?.absoluteString {
            parent.onURLChange?(currentURL)
        }
    }
}

// MARK: - macOS Browser Window Manager

#if os(macOS)
class InAppBrowserWindowManager: NSObject, NSWindowDelegate {
    static let shared = InAppBrowserWindowManager()
    private var window: NSWindow?

    /// Set while we're waiting for an exit-full-screen transition to finish
    /// before tearing the window down. Calling `orderOut` on a window that is
    /// in (or mid-transition to) native full-screen leaves macOS stuck in the
    /// now-empty full-screen Space — a black screen with no way to recover. So
    /// when the user hits Done / Cmd-W in full-screen we exit full-screen first
    /// and defer the actual teardown to `windowDidExitFullScreen`.
    private var pendingCloseAfterFullScreenExit = false

    /// Open a URL in the in-app browser window
    func open(url: URL, title: String = "Browser") {
        // If there's already a window, navigate to the new URL
        if let existingWindow = window, existingWindow.isVisible {
            // Find the WKWebView in the hosting view and navigate
            if let hostingView = existingWindow.contentView {
                navigateExistingWebView(in: hostingView, to: url)
                existingWindow.makeKeyAndOrderFront(nil)
            }
            return
        }

        let view = WebView(
            url: url,
            onDismiss: { [weak self] in
                self?.close()
            }
        )
        let hostingView = NSHostingView(rootView: view)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 768),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.title = title
        window.minSize = NSSize(width: 500, height: 400)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)

        self.window = window
    }

    func close() {
        guard let win = window else { return }
        beginClose(win)
    }

    /// If the window is in native full-screen, exit full-screen first and let
    /// `windowDidExitFullScreen` finish the teardown; otherwise tear down now.
    /// Hiding a full-screen window directly strands macOS on a black, empty
    /// full-screen Space.
    private func beginClose(_ win: NSWindow) {
        if win.styleMask.contains(.fullScreen) {
            pendingCloseAfterFullScreenExit = true
            win.toggleFullScreen(nil)   // teardown resumes in windowDidExitFullScreen
            return
        }
        tearDown(win)
    }

    /// Hide the window immediately so it feels responsive, but keep it alive.
    /// Navigate WKWebViews to about:blank to fully cancel network activity,
    /// then tear down after the navigation settles.
    private func tearDown(_ win: NSWindow) {
        win.orderOut(nil)
        quiesceWebViews(in: win) {
            // Now safe to close — no active network callbacks will fire during dealloc.
            win.contentView = nil
            if self.window === win { self.window = nil }
        }
    }

    /// Resume a deferred close once AppKit has finished animating out of
    /// full-screen. Guarded by `pendingCloseAfterFullScreenExit` so a normal
    /// user-initiated exit-full-screen (without a pending close) is left alone.
    func windowDidExitFullScreen(_ notification: Notification) {
        guard pendingCloseAfterFullScreenExit,
              let win = notification.object as? NSWindow else { return }
        pendingCloseAfterFullScreenExit = false
        tearDown(win)
    }

    /// Reload the in-app browser if it's open. Used by the code editor's
    /// live-preview-on-save flow so the user sees their changes without
    /// having to alt-tab to the browser and hit refresh.
    @discardableResult
    func reloadIfOpen() -> Bool {
        guard let win = window, win.isVisible, let contentView = win.contentView else {
            return false
        }
        for webView in collectWebViews(in: contentView) {
            // reload() reuses cached resources, but for a remote rclone-served
            // file the underlying file changed on disk — use reloadFromOrigin
            // to bypass any cached HTML.
            webView.reloadFromOrigin()
        }
        return true
    }

    /// True when the browser window is currently visible.
    var isOpen: Bool {
        window?.isVisible == true
    }

    /// Intercept the red X / Cmd+W close button. Return false to prevent AppKit from
    /// immediately tearing down the view hierarchy (which crashes when WKWebView has
    /// active network requests). Instead, hide the window and quiesce the WebView first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Exit full-screen first if needed, then hide + quiesce + tear down.
        // (Closing a full-screen window directly strands macOS on a black
        // empty Space.)
        beginClose(sender)
        return false  // We handle teardown ourselves (possibly after exiting full-screen)
    }

    /// Navigate all WKWebViews to about:blank to fully drain in-flight network requests,
    /// stop loading, and nil delegates, then call completion after a short settle period.
    private func quiesceWebViews(in window: NSWindow, completion: @escaping () -> Void) {
        guard let contentView = window.contentView else {
            completion()
            return
        }
        let webViews = collectWebViews(in: contentView)
        for webView in webViews {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            // Navigate to blank page to cancel all pending resource loads.
            // stopLoading() alone doesn't cancel subresource/XHR/WebSocket activity.
            webView.loadHTMLString("", baseURL: nil)
        }
        // Give the blank navigation + close animation time to complete.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            completion()
        }
    }

    private func collectWebViews(in view: NSView) -> [WKWebView] {
        var result: [WKWebView] = []
        if let webView = view as? WKWebView {
            result.append(webView)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectWebViews(in: subview))
        }
        return result
    }

    private func navigateExistingWebView(in view: NSView, to url: URL) {
        // Traverse the view hierarchy to find the WKWebView
        for subview in view.subviews {
            if let webView = subview as? WKWebView {
                if url.isFileURL {
                    webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
                } else {
                    var request = URLRequest(url: url)
                    // Only attach credentials for localhost requests
                    let isLocal = url.host == "localhost" || url.host == "127.0.0.1" || url.host == "::1"
                    if isLocal {
                        let password = Rclone.getInstance().sharedPassword
                        if !password.isEmpty {
                            let credentialData = "\(defaultUser):\(password)".data(using: .utf8)!
                            let base64 = credentialData.base64EncodedString()
                            request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
                        }
                    }
                    webView.load(request)
                }
                return
            }
            navigateExistingWebView(in: subview, to: url)
        }
    }
}
#endif

// MARK: - Sensitive-content browser gate (snapshot analysis, best effort)

/// Sensitive-content gate for the in-app browser: after each page load
/// the gate snapshots the RENDERED page and runs the same
/// SensitiveContentAnalysis verdict every other media surface uses
/// (thumbnails, gallery, QuickLook). Flagged pages get the standard
/// blurred interstitial; the reveal exists only for verified adults.
///
/// Surface-matrix decision: snapshot analysis (load + a late re-pass for
/// late-painting media) was chosen over blanket-blocking the browser for
/// minors because the browser's primary use is previewing the user's OWN
/// rendered files (HTML/Markdown/served previews). Trade-off: content
/// scrolled in after the passes can evade a snapshot — that's the
/// "best-effort for live web" caveat. Analysis failures FAIL CLOSED.
@MainActor
final class BrowserSensitiveGate: ObservableObject {
    @Published private(set) var presentation: SensitiveShieldPresentation = .none
    private var currentKey = ""
    /// Chain logging so `log show` can PROVE didFinish → snapshot →
    /// analyzer → verdict → overlay fired (QA round-5 requirement).
    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "SensitiveGuard")

    /// Recurring re-check timer (build-854 #4). A page that loads clean and
    /// then streams sensitive media in later (infinite-scroll feeds,
    /// XHR-driven galleries, lazy <img> that paint after the load passes)
    /// would evade the one-shot didFinish snapshot. So while a page is
    /// visible we re-snapshot + re-analyze on a fixed interval; the pass is
    /// cancelled when navigation restarts, the gate is torn down, or the
    /// app backgrounds. Each pass uses a fresh attempt key so it never hits
    /// a cached verdict for stale pixels.
    private var intervalTimer: Timer?
    private weak var monitoredWebView: WKWebView?
    private var intervalAttempt = 0
    /// How often the visible page is re-analyzed. Long enough not to thrash
    /// SCA, short enough to catch content that scrolls/loads in.
    static let recheckInterval: TimeInterval = 4.0

    /// Snapshot-acquisition seam. Production captures the live WKWebView via
    /// `takeSnapshot`. Tests override it: in a headless device test run the
    /// host window may hand the render server no frame, so `takeSnapshot`'s
    /// completion can return blank — or never fire at all — which made the
    /// end-to-end didFinish→snapshot→analyze→overlay test flaky mid-suite.
    /// Injecting deterministic pixels keeps that wiring verifiable while real
    /// pixel rendering is checked separately (and environment-gated).
    var snapshotProvider: (WKWebView, @escaping @Sendable (ESPlatformImage?, (any Error)?) -> Void) -> Void = { webView, completion in
        webView.takeSnapshot(with: nil, completionHandler: completion)
    }

    /// New navigation: clear the shield until the fresh verdict lands
    /// (the snapshot passes re-shield as needed) and stop any interval
    /// re-checks against the old page.
    func navigationStarted() {
        presentation = .none
        stopIntervalRechecks()
    }

    /// Page finished: snapshot now, once more after late media paints, then
    /// keep re-checking on an interval while the page stays visible.
    func pageDidFinish(_ webView: WKWebView) {
        Self.logger.notice("🛡️ [Browser] didFinish fired for \(LogRedaction.name(webView.url?.absoluteString ?? "about:blank"), privacy: .public) — guardActive=\(SensitiveMediaGuard.shared.isGuardActive)")
        guard SensitiveMediaGuard.shared.isGuardActive else {
            presentation = .none
            stopIntervalRechecks()
            return
        }
        let key = "browser:" + (webView.url?.absoluteString ?? "about:blank")
        currentKey = key
        judge(webView, key: key, attempt: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self, weak webView] in
            guard let self, let webView, self.currentKey == key else { return }
            self.judge(webView, key: key, attempt: 1)
        }
        startIntervalRechecks(for: webView, key: key)
    }

    /// Begin the periodic re-analysis loop for the visible page.
    private func startIntervalRechecks(for webView: WKWebView, key: String) {
        stopIntervalRechecks()
        monitoredWebView = webView
        intervalAttempt = 1
        let timer = Timer.scheduledTimer(withTimeInterval: Self.recheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.intervalTick(key: key) }
        }
        // Keep firing while the user scrolls (RunLoop common modes).
        RunLoop.main.add(timer, forMode: .common)
        intervalTimer = timer
        Self.logger.notice("🛡️ [Browser] interval re-check armed (every \(Self.recheckInterval, format: .fixed(precision: 1))s) for \(LogRedaction.text(key), privacy: .public)")
    }

    /// One scheduled re-analysis pass; self-cancels when the page changed,
    /// the guard turned off, or the web view went away.
    private func intervalTick(key: String) {
        guard currentKey == key, let webView = monitoredWebView else {
            stopIntervalRechecks()
            return
        }
        guard SensitiveMediaGuard.shared.isGuardActive else {
            stopIntervalRechecks()
            return
        }
        intervalAttempt += 1
        Self.logger.notice("🛡️ [Browser] interval re-check tick \(self.intervalAttempt) for \(LogRedaction.text(key), privacy: .public)")
        judge(webView, key: key, attempt: intervalAttempt)
    }

    /// Stop the interval loop (navigation, teardown, or background).
    func stopIntervalRechecks() {
        intervalTimer?.invalidate()
        intervalTimer = nil
        monitoredWebView = nil
    }

    deinit {
        intervalTimer?.invalidate()
    }

    /// Verified-adult reveal for the current page (session-only, same
    /// policy gate as every other surface — no-op for minors/unknown).
    func reveal() {
        SensitiveMediaGuard.shared.reveal(currentKey)
        if SensitiveMediaGuard.shared.canRevealSensitiveContent {
            presentation = .none
            // The user explicitly revealed this page; stop re-shielding it
            // on the interval (the reveal is the verified-adult bypass).
            stopIntervalRechecks()
        }
    }

    private func judge(_ webView: WKWebView, key: String, attempt: Int) {
        snapshotProvider(webView) { [weak self] image, error in
            Task { @MainActor [weak self] in
                guard let self, self.currentKey == key else { return }
                Self.logger.notice("🛡️ [Browser] takeSnapshot attempt \(attempt) returned image=\(image != nil) size=\(LogRedaction.text(image.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "nil"), privacy: .public) error=\(LogRedaction.text(error?.localizedDescription ?? "none"), privacy: .public)")
                let center = SensitiveMediaGuard.shared
                guard center.isGuardActive else {
                    self.presentation = .none
                    return
                }
                let verdict: SensitiveContentVerdict
                if let image, let cg = SensitiveMediaGuard.cgImage(from: image) {
                    // Per-attempt key: the late pass must re-analyze the
                    // (possibly different) pixels, not hit a cached verdict.
                    verdict = await center.verdict(forKey: "\(key)#\(attempt)", image: cg)
                } else {
                    verdict = .analysisFailed // fail closed
                }
                Self.logger.notice("🛡️ [Browser] verdict attempt \(attempt): \(LogRedaction.text(String(describing: verdict)), privacy: .public)")
                let decided = SensitiveShieldPresentation.decide(
                    verdict: verdict,
                    guardActive: center.isGuardActive,
                    revealed: center.isRevealed(self.currentKey),
                    canReveal: center.canRevealSensitiveContent
                )
                // Passes only ever ESCALATE: a safe late pass never
                // unshields a flagged first pass.
                if decided.isShielded || attempt == 0 {
                    self.presentation = decided
                    Self.logger.notice("🛡️ [Browser] overlay presentation now: \(LogRedaction.text(String(describing: decided)), privacy: .public)")
                }
            }
        }
    }
}

/// The browser's blurred interstitial. Covers the web view entirely and
/// swallows interaction while shielded.
struct BrowserSensitiveShieldOverlay: View {
    @ObservedObject var gate: BrowserSensitiveGate
    /// Observe the guard so the reveal-button gate re-evaluates live if the
    /// user's age determination changes during a session.
    @ObservedObject private var guardCenter = SensitiveMediaGuard.shared

    private var isError: Bool {
        gate.presentation == .errorWithReveal || gate.presentation == .errorNoReveal
    }

    /// THE age gate for the reveal affordance. A reveal button appears ONLY
    /// when the page is shielded AND the user is Declared-Age-Range-verified
    /// 18+ (canRevealSensitiveContent). For minors and undetermined/
    /// unverified users the page is blocked ENTIRELY — no "Show Anyway", no
    /// way through. This is a belt-and-suspenders check on top of
    /// SensitiveShieldPresentation.decide so the browser overlay can never
    /// surface a reveal for a non-adult even if `presentation` were stale.
    /// (The verified-adult bypass, when on, already auto-reveals before we
    /// get here via decide() → .none.)
    private var showsRevealButton: Bool {
        gate.presentation.showsRevealButton && guardCenter.canRevealSensitiveContent
    }

    var body: some View {
        if gate.presentation.isShielded {
            ZStack {
                // STATUS-BAR COVERAGE (es.browser.sca-statusbar): the web content
                // extends under the top status bar, so the cover must too. Without
                // ignoresSafeArea(.all) the ultraThinMaterial stopped at the safe
                // area and sensitive content peeked through at the very top. The
                // scrim now spans the full bleed (status bar + bottom) as one
                // cohesive blocked surface.
                Rectangle().fill(.ultraThinMaterial)
                    .ignoresSafeArea(.all)
                VStack(spacing: 8) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "eye.slash.fill")
                        .font(.title)
                        .foregroundColor(.secondary)
                    Text(isError ? "Couldn't Check Page" : "Sensitive Content")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    if showsRevealButton {
                        Button("Show Anyway") { gate.reveal() }
                            .buttonStyle(.bordered)
                    }
                }
                .padding()
            }
            .ignoresSafeArea(.all)
            .contentShape(Rectangle())
            .onTapGesture {}
        }
    }
}
