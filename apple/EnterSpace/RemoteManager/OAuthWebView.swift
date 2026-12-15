//
//  OAuthWebView.swift
//  Enter Space
//
//  Created by Blaine Miller on 1/21/26.
//
//  Fallback OAuth web view for when ASWebAuthenticationSession
//  cannot handle HTTP callback URLs (e.g., after deprecation)
//

import SwiftUI
import WebKit

/// Strip sensitive query parameters (code, token, state) from URLs before logging
private func sanitizedForLog(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return url.absoluteString
    }
    let sensitiveParams: Set<String> = ["code", "token", "access_token", "state"]
    components.queryItems = components.queryItems?.map { item in
        if sensitiveParams.contains(item.name) {
            return URLQueryItem(name: item.name, value: "[REDACTED]")
        }
        return item
    }
    return components.string ?? url.absoluteString
}

#if os(iOS)
/// Fallback OAuth web view using WKWebView for iOS
/// Used when ASWebAuthenticationSession fails to handle HTTP callbacks
struct OAuthWebView: UIViewRepresentable {
    let url: URL
    let onCodeReceived: () -> Void
    let onCancel: () -> Void
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeReceived: onCodeReceived, onCancel: onCancel, isLoadingBinding: $isLoading)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Use default data store to allow cookies/session sharing
        // This helps with OAuth providers that check for existing sessions

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.backgroundColor = .systemBackground
        webView.isOpaque = false
        webView.scrollView.backgroundColor = .systemBackground
        // Use a Safari-like user agent so providers like Box don't block
        // WKWebView as an "insecure browser" during SSO flows
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

        print("🌐 [OAuthWebView] Loading URL: \(sanitizedForLog(url))")
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    class Coordinator: NSObject, WKNavigationDelegate {
        let onCodeReceived: () -> Void
        let onCancel: () -> Void
        var isLoadingBinding: Binding<Bool>
        private var hasCompleted = false

        init(onCodeReceived: @escaping () -> Void, onCancel: @escaping () -> Void, isLoadingBinding: Binding<Bool>) {
            self.onCodeReceived = onCodeReceived
            self.onCancel = onCancel
            self.isLoadingBinding = isLoadingBinding
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            print("🌐 [OAuthWebView] Started loading: \(webView.url.map { sanitizedForLog($0) } ?? "nil")")
            DispatchQueue.main.async {
                self.isLoadingBinding.wrappedValue = true
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url {
                print("🌐 [OAuthWebView] Navigation to: \(sanitizedForLog(url))")

                // Check if this is the OAuth CALLBACK (not the initial auth request)
                // The callback will have a 'code' parameter from the OAuth provider
                if (url.host == "localhost" || url.host == "127.0.0.1") && isOAuthCallback(url) {
                    print("🌐 [OAuthWebView] OAuth callback detected!")
                    // rclone's server will handle this callback
                    // Allow the navigation so rclone receives the code
                    decisionHandler(.allow)

                    // Mark as completed after a short delay to let rclone process
                    if !hasCompleted {
                        hasCompleted = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            self.onCodeReceived()
                        }
                    }
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            print("🌐 [OAuthWebView] Finished loading: \(webView.url.map { sanitizedForLog($0) } ?? "nil")")
            DispatchQueue.main.async {
                self.isLoadingBinding.wrappedValue = false
            }

            // Check if we landed on localhost with OAuth callback (has code parameter)
            if let url = webView.url,
               (url.host == "localhost" || url.host == "127.0.0.1"),
               isOAuthCallback(url),
               !hasCompleted {
                hasCompleted = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.onCodeReceived()
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            print("🌐 [OAuthWebView] Navigation failed: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.isLoadingBinding.wrappedValue = false
            }

            // Localhost redirect might "fail" but rclone still receives the code
            if let url = webView.url,
               (url.host == "localhost" || url.host == "127.0.0.1"),
               isOAuthCallback(url) {
                if !hasCompleted {
                    hasCompleted = true
                    onCodeReceived()
                }
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            print("🌐 [OAuthWebView] Provisional navigation failed: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.isLoadingBinding.wrappedValue = false
            }
        }

        /// Check if the URL is an OAuth callback (has code or error parameter)
        /// The initial auth URL (e.g., /auth?state=xxx) should NOT trigger completion
        private func isOAuthCallback(_ url: URL) -> Bool {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return false
            }
            let queryItems = components.queryItems ?? []
            // OAuth callback will have 'code' on success or 'error' on failure
            return queryItems.contains { $0.name == "code" || $0.name == "error" }
        }
    }
}

/// Container view for OAuth web view with navigation controls
struct OAuthWebViewContainer: View {
    let url: URL
    let onComplete: () -> Void
    let onCancel: () -> Void
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            // Custom header bar to ensure it's always visible
            HStack {
                Button("Cancel") {
                    onCancel()
                }
                .foregroundColor(.blue)

                Spacer()

                Text("Sign In")
                    .font(.headline)

                Spacer()

                // Invisible spacer button for alignment
                Button("Cancel") {}
                    .opacity(0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(Color(UIColor.secondarySystemBackground))

            ZStack {
                OAuthWebView(url: url, onCodeReceived: onComplete, onCancel: onCancel, isLoading: $isLoading)
                    .background(Color(UIColor.systemBackground))

                if isLoading {
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Loading...")
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
        .background(Color(UIColor.systemBackground))
    }
}

#elseif os(macOS)
/// Fallback OAuth web view using WKWebView for macOS
struct OAuthWebView: NSViewRepresentable {
    let url: URL
    let onCodeReceived: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeReceived: onCodeReceived, onCancel: onCancel)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        // Use a Safari-like user agent so providers like Box don't block
        // WKWebView as an "insecure browser" during SSO flows
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    class Coordinator: NSObject, WKNavigationDelegate {
        let onCodeReceived: () -> Void
        let onCancel: () -> Void
        private var hasCompleted = false

        init(onCodeReceived: @escaping () -> Void, onCancel: @escaping () -> Void) {
            self.onCodeReceived = onCodeReceived
            self.onCancel = onCancel
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url {
                // Check if this is the OAuth CALLBACK (not the initial auth request)
                // The callback will have a 'code' parameter from the OAuth provider
                if (url.host == "localhost" || url.host == "127.0.0.1") && isOAuthCallback(url) {
                    decisionHandler(.allow)

                    if !hasCompleted {
                        hasCompleted = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                            self.onCodeReceived()
                        }
                    }
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let url = webView.url,
               (url.host == "localhost" || url.host == "127.0.0.1"),
               isOAuthCallback(url),
               !hasCompleted {
                hasCompleted = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.onCodeReceived()
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if let url = webView.url,
               (url.host == "localhost" || url.host == "127.0.0.1"),
               isOAuthCallback(url) {
                if !hasCompleted {
                    hasCompleted = true
                    onCodeReceived()
                }
            }
        }

        /// Check if the URL is an OAuth callback (has code or error parameter)
        private func isOAuthCallback(_ url: URL) -> Bool {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return false
            }
            let queryItems = components.queryItems ?? []
            return queryItems.contains { $0.name == "code" || $0.name == "error" }
        }
    }
}

/// Container view for OAuth web view with navigation controls (macOS)
struct OAuthWebViewContainer: View {
    let url: URL
    let onComplete: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Text("Sign In")
                    .font(.headline)

                Spacer()

                // Spacer button for alignment
                Button("Cancel") {}
                    .opacity(0)
            }
            .padding()
            .background(.bar)

            OAuthWebView(url: url, onCodeReceived: onComplete, onCancel: onCancel)
        }
        .frame(minWidth: 500, minHeight: 600)
    }
}
#endif
