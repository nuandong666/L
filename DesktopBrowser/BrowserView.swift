import Combine
import Foundation
import SwiftUI
import UIKit
import WebKit
import os

@main
struct DesktopBrowserApp: App {
    var body: some Scene {
        WindowGroup {
            BrowserView()
        }
    }
}

@MainActor
private final class Browser: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var pageURL: URL?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var isLoading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var errorMessage: String?

    let webView: WKWebView
    private var observations: AnyCancellable?
    private let log = Logger(subsystem: "local.desktopbrowser", category: "navigation")

    private static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.6 Safari/605.1.15"

    private static let githubAssetsScript = """
        (() => {
            if (location.hostname !== 'github.com' && !location.hostname.endsWith('.github.com')) return;
            const pending = new WeakSet();

            const loadAssets = async fragment => {
                if (pending.has(fragment) || !fragment.isConnected) return;
                const details = fragment.closest('details');
                if (details && !details.open) return;
                const source = fragment.getAttribute('src');
                if (!source || !source.includes('/expanded_assets/')) return;
                pending.add(fragment);

                const controller = new AbortController();
                const timeout = setTimeout(() => controller.abort(), 20000);
                try {
                    const response = await fetch(source, {
                        credentials: 'include',
                        cache: 'no-store',
                        headers: { Accept: 'text/html' },
                        signal: controller.signal
                    });
                    if (!response.ok) throw new Error('HTTP ' + response.status);
                    const html = await response.text();
                    const container = document.createElement('div');
                    container.innerHTML = html;
                    if (fragment.isConnected) fragment.replaceWith(container);
                } catch (_) {
                    if (!fragment.isConnected) return;
                    const link = document.createElement('a');
                    link.href = source;
                    link.textContent = '直接打开 Assets 列表';
                    fragment.replaceWith(link);
                } finally {
                    clearTimeout(timeout);
                }
            };

            const scan = () => {
                for (const fragment of document.querySelectorAll('include-fragment[src*="/expanded_assets/"]')) {
                    loadAssets(fragment);
                }
            };

            let timer = null;
            const schedule = () => {
                clearTimeout(timer);
                timer = setTimeout(scan, 5000);
            };

            document.addEventListener('DOMContentLoaded', () => {
                schedule();
                if (document.body) {
                    new MutationObserver(schedule).observe(document.body, {
                        childList: true,
                        subtree: true,
                        attributes: true,
                        attributeFilter: ['open']
                    });
                }
            }, { once: true });
        })();
        """

    private static let desktopViewportScript = """
        (() => {
            let timer = null;

            const applyViewport = () => {
                const head = document.head;
                if (!head) return;
                const landscape = window.matchMedia('(orientation: landscape)').matches;
                const value = landscape ? 'width=1280' : 'width=1024';
                const viewports = head.querySelectorAll('meta[name="viewport" i]');
                if (viewports.length === 0) {
                    const viewport = document.createElement('meta');
                    viewport.name = 'viewport';
                    viewport.content = value;
                    head.appendChild(viewport);
                    return;
                }
                for (const viewport of viewports) {
                    if (viewport.content !== value) viewport.content = value;
                }
            };

            const scheduleViewport = () => {
                clearTimeout(timer);
                timer = setTimeout(applyViewport, 120);
            };

            const configureHead = () => {
                if (!document.head) return false;
                applyViewport();
                new MutationObserver(applyViewport).observe(document.head, {
                    childList: true,
                    subtree: true,
                    attributes: true,
                    attributeFilter: ['name', 'content']
                });
                return true;
            };

            if (!configureHead()) {
                const waitForHead = new MutationObserver(() => {
                    if (configureHead()) waitForHead.disconnect();
                });
                waitForHead.observe(document, { childList: true, subtree: true });
            }

            window.addEventListener('resize', scheduleViewport);
            window.addEventListener('orientationchange', scheduleViewport);
            window.addEventListener('pageshow', applyViewport);
        })();
        """

    private static let desktopNavigatorScript = """
        (() => {
            const userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.6 Safari/605.1.15";
            const override = (name, value) => {
                try {
                    Object.defineProperty(navigator, name, {
                        configurable: true,
                        get: () => value
                    });
                } catch (_) {}
            };
            override('userAgent', userAgent);
            override('appVersion', '5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.6 Safari/605.1.15');
            override('platform', 'MacIntel');
            override('maxTouchPoints', 0);
            const overrideScreen = (name, value) => {
                try {
                    Object.defineProperty(screen, name, {
                        configurable: true,
                        get: () => value
                    });
                } catch (_) {}
            };
            overrideScreen('width', 1440);
            overrideScreen('height', 900);
            overrideScreen('availWidth', 1440);
            overrideScreen('availHeight', 900);
            for (const target of [window, typeof Window === 'undefined' ? null : Window.prototype,
                                  typeof Document === 'undefined' ? null : Document.prototype,
                                  typeof Element === 'undefined' ? null : Element.prototype]) {
                if (!target) continue;
                for (const name of ['ontouchstart', 'ontouchmove', 'ontouchend', 'ontouchcancel']) {
                    try { delete target[name]; } catch (_) {}
                }
            }
        })();
        """

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.desktopViewportScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.desktopNavigatorScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.githubAssetsScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.customUserAgent = Self.desktopUserAgent
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.keyboardDismissMode = .interactive
        observations = Publishers.MergeMany([
            webView.publisher(for: \.url).map { _ in () }.eraseToAnyPublisher(),
            webView.publisher(for: \.canGoBack).map { _ in () }.eraseToAnyPublisher(),
            webView.publisher(for: \.canGoForward).map { _ in () }.eraseToAnyPublisher(),
            webView.publisher(for: \.isLoading).map { _ in () }.eraseToAnyPublisher(),
            webView.publisher(for: \.estimatedProgress).map { _ in () }.eraseToAnyPublisher()
        ]).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshState()
            }
        }
    }

    func open(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard let url = Self.destination(for: text) else {
            errorMessage = "网址无效，请输入 HTTP 或 HTTPS 网址。"
            return nil
        }
        errorMessage = nil
        webView.load(Self.desktopRequest(for: url))
        return url
    }

    func clearError() {
        errorMessage = nil
    }

    func loadDesktopVersion() {
        guard let currentURL = webView.url else { return }
        var components = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)
        if let host = components?.host?.lowercased(),
           let prefix = ["m.", "mobile.", "wap."].first(where: { host.hasPrefix($0) }) {
            components?.host = String(host.dropFirst(prefix.count))
        }
        let targetURL = components?.url ?? currentURL
        webView.load(Self.desktopRequest(for: targetURL))
    }

    private static func desktopRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("?0", forHTTPHeaderField: "Sec-CH-UA-Mobile")
        request.setValue("\"macOS\"", forHTTPHeaderField: "Sec-CH-UA-Platform")
        return request
    }

    private static func destination(for text: String) -> URL? {
        let leading = text.prefix { !"/?#".contains($0) }
        if text.contains("://") || text.lowercased().hasPrefix("https:") || text.lowercased().hasPrefix("http:") {
            return webURL(text)
        }
        if !text.contains(where: \.isWhitespace), leading.contains(".") || leading == "localhost" || leading.hasPrefix("localhost:") {
            return webURL("https://\(text)")
        }
        if !text.contains(where: \.isWhitespace), leading.contains(":") { return nil }
        var search = URLComponents()
        search.scheme = "https"
        search.host = "duckduckgo.com"
        search.path = "/"
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        search.percentEncodedQuery = search.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return search.url
    }

    private static func webURL(_ text: String) -> URL? {
        guard let parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    private func refreshState() {
        if pageURL != webView.url { pageURL = webView.url }
        if canGoBack != webView.canGoBack { canGoBack = webView.canGoBack }
        if canGoForward != webView.canGoForward { canGoForward = webView.canGoForward }
        if isLoading != webView.isLoading { isLoading = webView.isLoading }
        if progress != webView.estimatedProgress { progress = webView.estimatedProgress }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = .desktop
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        errorMessage = nil
        log.debug("Page navigation started")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        log.debug("Page navigation finished")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        show(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        show(error)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           let scheme = navigationAction.request.url?.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            webView.load(navigationAction.request)
        }
        return nil
    }

    private func show(_ error: Error) {
        let failure = error as NSError
        guard !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) else { return }
        log.error("Page navigation failed: \(failure.domain, privacy: .public) (\(failure.code))")
        errorMessage = failure.localizedDescription
    }
}

private struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

@MainActor
private struct BrowserView: View {
    @StateObject private var browser = Browser()
    @State private var address = ""
    @State private var shareItem: ShareItem?
    @FocusState private var editingAddress: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("输入网址或搜索词", text: $address)
                    .textContentType(.URL)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .submitLabel(.go)
                    .focused($editingAddress)
                    .onSubmit(openAddress)
                    .textFieldStyle(.roundedBorder)
                    .toolbar {
                        ToolbarItemGroup(placement: .keyboard) {
                            Button("取消", action: cancelEditing)
                            Spacer()
                            Button("前往", action: openAddress)
                                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                if browser.isLoading {
                    iconButton("停止", icon: "xmark") { browser.webView.stopLoading() }
                } else {
                    iconButton("刷新", icon: "arrow.clockwise") { browser.webView.reload() }
                        .disabled(browser.pageURL == nil)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            if browser.isLoading {
                ProgressView(value: browser.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .scaleEffect(x: 1, y: 0.5)
            } else {
                Divider()
            }
            if let error = browser.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(.footnote)
                    Spacer()
                    Button("关闭", action: browser.clearError)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            ZStack {
                WebPage(webView: browser.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if browser.pageURL == nil, !browser.isLoading {
                    VStack(spacing: 8) {
                        Text("桌面浏览器").font(.title2.bold())
                        Text("默认使用电脑网站布局").foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                    .allowsHitTesting(false)
                }
            }
            Divider()
            HStack {
                toolbarButton("后退", icon: "chevron.left") { browser.webView.goBack() }
                    .disabled(!browser.canGoBack)
                Spacer()
                toolbarButton("前进", icon: "chevron.right") { browser.webView.goForward() }
                    .disabled(!browser.canGoForward)
                Spacer()
                toolbarButton("电脑版", icon: "desktopcomputer", action: browser.loadDesktopVersion)
                    .disabled(browser.pageURL == nil)
                Spacer()
                toolbarButton("分享", icon: "square.and.arrow.up") {
                    if let url = browser.pageURL { shareItem = ShareItem(url: url) }
                }
                .disabled(browser.pageURL == nil)
            }
            .padding(.horizontal, 24)
        }
        .ignoresSafeArea(.keyboard)
        .onChange(of: browser.pageURL) { url in
            if !editingAddress, let url { address = url.absoluteString }
        }
        .sheet(item: $shareItem) { item in
            ActivityView(items: [item.url])
        }
    }

    private func openAddress() {
        guard let url = browser.open(address) else { return }
        address = url.absoluteString
        editingAddress = false
    }

    private func cancelEditing() {
        address = browser.pageURL?.absoluteString ?? ""
        editingAddress = false
    }

    private func iconButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(width: 36, height: 36)
        }
        .accessibilityLabel(title)
    }

    private func toolbarButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(minWidth: 44, minHeight: 40)
        }
        .accessibilityLabel(title)
    }
}

@MainActor
private struct ActivityView: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

@MainActor
private struct WebPage: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
