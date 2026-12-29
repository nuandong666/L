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

enum DownloadState {
    case running(name: String, fraction: Double?)
    case finished(name: String, fileURL: URL)
    case failed(name: String, message: String)
}

enum DownloadOutcome {
    case finished(name: String, fileURL: URL)
    case failed(name: String, message: String)

    var state: DownloadState {
        switch self {
        case .finished(let name, let fileURL): return .finished(name: name, fileURL: fileURL)
        case .failed(let name, let message): return .failed(name: name, message: message)
        }
    }
}

@MainActor
private final class BrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    @Published private(set) var pageTitle = "新标签页"
    @Published private(set) var pageURL: URL?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    @Published private(set) var previousURL: URL?
    @Published private(set) var nextURL: URL?
    @Published private(set) var isLoading = false
    @Published private(set) var progress = 0.0
    @Published private(set) var errorMessage: String?
    @Published private(set) var download: DownloadState?

    let webView: WKWebView
    var openPopup: (@MainActor (WKWebViewConfiguration) -> WKWebView?)?
    var closePopup: (@MainActor () -> Void)?
    private var observations: AnyCancellable?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadObservation: AnyCancellable?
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
            const tapStyleId = '__desktop_tap_style';
            const viewportMetaId = '__desktop_viewport';

            const ensureTapStyle = () => {
                if (document.head.querySelector('#' + tapStyleId)) return;
                const style = document.createElement('style');
                style.id = tapStyleId;
                style.textContent = '*, *::before, *::after { touch-action: manipulation; }';
                document.head.appendChild(style);
            };

            const nonTextInputTypes = ['button', 'submit', 'reset', 'checkbox', 'radio', 'range', 'color', 'file', 'image'];
            const originalFonts = new WeakMap();

            document.addEventListener('focusin', (event) => {
                const target = event.target;
                if (!target || typeof target.matches !== 'function') return;
                if (!target.matches('input, textarea, select')) return;
                const type = typeof target.type === 'string' ? target.type.toLowerCase() : '';
                if (nonTextInputTypes.includes(type)) return;
                let size = 0;
                try {
                    size = parseFloat(window.getComputedStyle(target).fontSize) || 0;
                } catch (_) {}
                if (size > 0 && size < 16) {
                    originalFonts.set(target, target.style.fontSize);
                    target.style.setProperty('font-size', '16px', 'important');
                }
            }, true);

            document.addEventListener('focusout', (event) => {
                const target = event.target;
                if (!target || !originalFonts.has(target)) return;
                const previous = originalFonts.get(target);
                if (previous) {
                    target.style.setProperty('font-size', previous);
                } else {
                    target.style.removeProperty('font-size');
                }
                originalFonts.delete(target);
            }, true);

            const applyViewport = () => {
                const head = document.head;
                if (!head) return;
                ensureTapStyle();
                const own = head.querySelector('meta[name="viewport" i]:not(#' + viewportMetaId + ')');
                const injected = head.querySelector('#' + viewportMetaId);
                if (own) {
                    // 响应式站点自带 viewport：尊重站点意图，不覆盖
                    if (injected) injected.remove();
                    return;
                }
                // 纯桌面页面（无 viewport）：给桌面布局宽度，由 WebKit 整体缩放到屏幕
                const value = window.innerWidth > window.innerHeight ? 'width=1280' : 'width=1024';
                if (injected) {
                    if (injected.content !== value) injected.content = value;
                    return;
                }
                const viewport = document.createElement('meta');
                viewport.name = 'viewport';
                viewport.id = viewportMetaId;
                viewport.content = value;
                head.appendChild(viewport);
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
            const defProp = Object.defineProperty;
            const removeProp = (owner, name) => {
                try { delete owner[name]; } catch (_) {}
            };

            const nativeGetter = (name, value) => {
                const getter = () => value;
                try {
                    return new Proxy(getter, {
                        get: (target, prop, receiver) => {
                            if (prop === 'toString') {
                                return () => 'function get ' + name + '() { [native code] }';
                            }
                            return Reflect.get(target, prop, receiver);
                        }
                    });
                } catch (_) {
                    return getter;
                }
            };

            const override = (prototype, instance, name, value) => {
                const descriptor = {
                    configurable: true,
                    enumerable: true,
                    get: nativeGetter(name, value)
                };
                if (prototype && name in prototype) {
                    try {
                        defProp(prototype, name, descriptor);
                        return;
                    } catch (_) {}
                }
                try { defProp(instance, name, descriptor); } catch (_) {}
            };

            const navigatorPrototype = typeof Navigator === 'undefined' ? null : Navigator.prototype;
            const screenPrototype = typeof Screen === 'undefined' ? null : Screen.prototype;
            const overrideNavigator = (name, value) => override(navigatorPrototype, navigator, name, value);

            const desktopUserAgent = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/15.6 Safari/605.1.15';
            overrideNavigator('userAgent', desktopUserAgent);
            overrideNavigator('appVersion', desktopUserAgent.replace('Mozilla/', ''));
            overrideNavigator('platform', 'MacIntel');
            overrideNavigator('maxTouchPoints', 0);
            overrideNavigator('vendor', 'Apple Computer, Inc.');
            overrideNavigator('vendorSub', '');
            overrideNavigator('productSub', '20030107');
            overrideNavigator('language', 'zh-CN');
            overrideNavigator('languages', Object.freeze(['zh-CN', 'zh', 'en-US', 'en']));
            if ('webdriver' in navigator) {
                overrideNavigator('webdriver', false);
            }

            // Desktop Safari exposes no userAgentData at all; make its absence real
            removeProp(navigator, 'userAgentData');
            if (navigatorPrototype) removeProp(navigatorPrototype, 'userAgentData');

            for (const target of [window,
                                  typeof Window === 'undefined' ? null : Window.prototype,
                                  typeof Document === 'undefined' ? null : Document.prototype,
                                  typeof Element === 'undefined' ? null : Element.prototype]) {
                if (!target) continue;
                for (const name of ['ontouchstart', 'ontouchmove', 'ontouchend', 'ontouchcancel']) {
                    removeProp(target, name);
                }
            }
            removeProp(window, 'orientation');
            removeProp(window, 'onorientationchange');

            const overrideScreen = (name, value) => override(screenPrototype, screen, name, value);
            overrideScreen('width', 1440);
            overrideScreen('height', 900);
            overrideScreen('availWidth', 1440);
            overrideScreen('availHeight', 860);
            overrideScreen('colorDepth', 24);
            overrideScreen('pixelDepth', 24);

        })();
        """

    private static let githubFileTreeScript = """
        (() => {
            if (location.hostname !== 'github.com') return;

            const selector = 'button[aria-controls="repos-file-tree"], button[data-testid="expand-file-tree-button-mobile"]';
            const buttonFor = target => target instanceof Element ? target.closest(selector) : null;
            let tap = null;
            let pending = null;

            const cancelPending = () => {
                if (!pending) return;
                clearTimeout(pending.timer);
                pending = null;
            };

            document.addEventListener('touchstart', event => {
                cancelPending();
                tap = null;
                if (event.touches.length !== 1) return;
                const button = buttonFor(event.target);
                if (!button || button.disabled) return;
                const touch = event.changedTouches[0];
                tap = { button, id: touch.identifier, x: touch.clientX, y: touch.clientY, time: event.timeStamp };
            }, { capture: true, passive: true });

            document.addEventListener('touchmove', event => {
                if (!tap) return;
                const touch = event.changedTouches[0];
                if (touch.identifier !== tap.id || Math.hypot(touch.clientX - tap.x, touch.clientY - tap.y) > 10) tap = null;
            }, { capture: true, passive: true });

            document.addEventListener('touchcancel', () => {
                tap = null;
                cancelPending();
            }, { capture: true, passive: true });

            document.addEventListener('touchend', event => {
                const ended = tap;
                tap = null;
                if (!ended || event.touches.length || event.timeStamp - ended.time > 500) return;
                const touch = event.changedTouches[0];
                if (touch.identifier !== ended.id || Math.hypot(touch.clientX - ended.x, touch.clientY - ended.y) > 10) return;
                const { button } = ended;
                if (buttonFor(document.elementFromPoint(touch.clientX, touch.clientY)) !== button) return;
                const expanded = button.getAttribute('aria-expanded');

                // Let WebKit deliver the native click first, including its legacy tap delay.
                pending = { button, timer: setTimeout(() => {
                    pending = null;
                    if (!event.defaultPrevented && button.isConnected && !button.disabled && button.getClientRects().length &&
                        button.getAttribute('aria-expanded') === expanded) button.click();
                }, 400) };
            }, { capture: true, passive: true });

            document.addEventListener('click', event => {
                if (pending && buttonFor(event.target) === pending.button) cancelPending();
            }, true);
        })();
        """

    private static func desktopConfiguration() -> WKWebViewConfiguration {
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
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.githubFileTreeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .defaultClient
        ))
        return configuration
    }

    init(configuration: WKWebViewConfiguration? = nil) {
        webView = WKWebView(frame: .zero, configuration: configuration ?? Self.desktopConfiguration())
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
            webView.publisher(for: \.estimatedProgress).map { _ in () }.eraseToAnyPublisher(),
            webView.publisher(for: \.title).map { _ in () }.eraseToAnyPublisher()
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
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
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
        search.host = "www.google.com"
        search.path = "/search"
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
        let back = webView.backForwardList.backItem?.url
        if previousURL != back { previousURL = back }
        let forward = webView.backForwardList.forwardItem?.url
        if nextURL != forward { nextURL = forward }
        if isLoading != webView.isLoading { isLoading = webView.isLoading }
        if progress != webView.estimatedProgress { progress = webView.estimatedProgress }
        let rawTitle = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let nextTitle = rawTitle.isEmpty ? (webView.url?.host ?? "新标签页") : rawTitle
        if pageTitle != nextTitle { pageTitle = nextTitle }
    }

    nonisolated private static func isDownloadResponse(_ response: HTTPURLResponse) -> Bool {
        let disposition = response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        if disposition.contains("attachment") { return true }
        let mime = (response.mimeType ?? "").lowercased()
        guard !mime.isEmpty else { return false }
        if mime.hasPrefix("text/") || mime.hasPrefix("image/")
            || mime.hasPrefix("video/") || mime.hasPrefix("audio/") { return false }
        if mime.contains("javascript") || mime.contains("xhtml") || mime.hasSuffix("+xml") { return false }
        let viewable: [String] = ["application/pdf", "application/json", "application/xml", "application/rss+xml"]
        if viewable.contains(mime) { return false }
        return true
    }

    nonisolated private static func sanitizedFileName(_ raw: String) -> String {
        let safe = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { "/\\:*?\"<>|".contains($0) })
            .joined(separator: "_")
        return safe.isEmpty ? "download" : String(safe.prefix(120))
    }

    nonisolated private static func storeDownloadedFile(_ temporaryURL: URL, named: String) -> DownloadOutcome {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DesktopBrowserDownloads", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var destination = directory.appendingPathComponent(named)
            if FileManager.default.fileExists(atPath: destination.path) {
                let base = (named as NSString).deletingPathExtension
                let ext = (named as NSString).pathExtension
                let suffix = ext.isEmpty ? "" : ".\(ext)"
                destination = directory.appendingPathComponent("\(base)-\(Int(Date().timeIntervalSince1970))\(suffix)")
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
            return .finished(name: named, fileURL: destination)
        } catch {
            return .failed(name: named, message: "保存失败：\(error.localizedDescription)")
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard navigationResponse.isForMainFrame,
              let response = navigationResponse.response as? HTTPURLResponse,
              let url = response.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              Self.isDownloadResponse(response) else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        startDownload(url: url, suggestedName: response.suggestedFilename ?? url.lastPathComponent)
    }

    func startDownload(url: URL, suggestedName: String) {
        cancelDownload()
        let name = Self.sanitizedFileName(suggestedName)
        download = .running(name: name, fraction: nil)
        log.info("⬇️ download started — url=\(url.absoluteString, privacy: .public) name=\(name, privacy: .public)")

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
        request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let referer = pageURL {
            request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        }

        let session = URLSession(configuration: .default)
        let task = session.downloadTask(with: request) { [weak self] temporaryURL, _, error in
            session.finishTasksAndInvalidate()
            let result: DownloadState
            if let error {
                result = .failed(name: name, message: "网络错误：\(error.localizedDescription)")
            } else if let temporaryURL {
                result = Self.storeDownloadedFile(temporaryURL, named: name).state
            } else {
                result = .failed(name: name, message: "服务器未返回文件内容")
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.downloadObservation = nil
                self.downloadTask = nil
                self.download = result
            }
        }
        downloadTask = task
        task.resume()

        downloadObservation = Publishers.MergeMany([
            task.publisher(for: \.countOfBytesReceived).map { _ in () }.eraseToAnyPublisher(),
            task.publisher(for: \.countOfBytesExpectedToSend).map { _ in () }.eraseToAnyPublisher()
        ])
        .sink { [weak task] _ in
            guard let task else { return }
            let expected = task.countOfBytesExpectedToSend
            let received = task.countOfBytesReceived
            guard expected > 0 else { return }
            Task { @MainActor [weak self] in
                guard let self, case .running(let runningName, let previous) = self.download else { return }
                let fraction = min(1.0, Double(received) / Double(expected))
                if fraction > (previous ?? -1) + 0.004 || fraction >= 1.0 {
                    self.download = .running(name: runningName, fraction: fraction)
                }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadObservation = nil
        download = nil
    }

    func dismissDownloadStatus() {
        if case .finished(_, let fileURL) = download {
            try? FileManager.default.removeItem(at: fileURL)
        }
        download = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = .desktop
        let url = navigationAction.request.url
        guard let scheme = url?.scheme?.lowercased() else {
            decisionHandler(.cancel, preferences)
            return
        }
        if scheme == "http" || scheme == "https" || scheme == "about" || scheme == "blob" {
            decisionHandler(.allow, preferences)
            return
        }
        if scheme == "bilibili" {
            if let fallback = Self.bilibiliFallbackURL(from: url) {
                webView.load(Self.desktopRequest(for: fallback))
            }
            decisionHandler(.cancel, preferences)
            return
        }
        if scheme == "intent" {
            if let fallback = Self.intentFallbackURL(from: url) {
                webView.load(Self.desktopRequest(for: fallback))
            }
            decisionHandler(.cancel, preferences)
            return
        }
        // Keep web-only navigation inside WKWebView instead of handing custom schemes to iOS apps.
        decisionHandler(.cancel, preferences)
    }

    private static func bilibiliFallbackURL(from url: URL?) -> URL? {
        guard let components = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }),
              let host = components.host?.lowercased() else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard let first = parts.first else { return nil }
        if host == "video" {
            let id = first.allSatisfy(\.isNumber) ? "av\(first)" : first
            guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
            return URL(string: "https://www.bilibili.com/video/\(id)")
        }
        if host == "bangumi", first == "play", parts.count >= 2 {
            let id = parts[1]
            guard id.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            return URL(string: "https://www.bilibili.com/bangumi/play/\(id)")
        }
        return nil
    }

    private static func intentFallbackURL(from url: URL?) -> URL? {
        guard let components = url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else { return nil }
        let fragmentFields = components.fragment?.split(separator: ";").map(String.init) ?? []
        if let fallbackField = fragmentFields.first(where: { $0.hasPrefix("S.browser_fallback_url=") }),
           let encoded = fallbackField.removingPercentEncoding,
           let fallback = String(encoded.dropFirst("S.browser_fallback_url=".count)).removingPercentEncoding,
           let fallbackURL = webURL(fallback) {
            return fallbackURL
        }
        guard let target = components.host, !target.isEmpty else { return nil }
        let schemeField = fragmentFields.first(where: { $0.hasPrefix("scheme=") })
        let scheme = schemeField.map { String($0.dropFirst("scheme=".count)) } ?? "https"
        guard scheme == "http" || scheme == "https" else { return nil }
        var web = URLComponents()
        web.scheme = scheme
        web.host = target
        web.path = components.path.isEmpty ? "/" : components.path
        web.query = components.query
        return web.url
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
        guard navigationAction.targetFrame == nil else { return nil }
        if let url = navigationAction.request.url, url.absoluteString != "about:blank" {
            guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        }
        return openPopup?(configuration)
    }

    func webViewDidClose(_ webView: WKWebView) {
        closePopup?()
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        let dialog = webDialog(message, from: frame)
        dialog.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler() })
        if !presentWebDialog(dialog) { completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        let dialog = webDialog(message, from: frame)
        dialog.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        dialog.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        if !presentWebDialog(dialog) { completionHandler(false) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        let dialog = webDialog(prompt, from: frame)
        dialog.addTextField { $0.text = defaultText }
        dialog.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        dialog.addAction(UIAlertAction(title: "确定", style: .default) { [weak dialog] _ in
            completionHandler(dialog?.textFields?.first?.text ?? "")
        })
        if !presentWebDialog(dialog) { completionHandler(nil) }
    }

    private func webDialog(_ message: String, from frame: WKFrameInfo) -> UIAlertController {
        let host = frame.securityOrigin.host
        let title = host.isEmpty ? "网页消息" : "网页消息 · \(host)"
        return UIAlertController(title: title, message: message, preferredStyle: .alert)
    }

    private func presentWebDialog(_ dialog: UIAlertController) -> Bool {
        guard let window = webView.window,
              window.windowScene?.activationState == .foregroundActive,
              let presenter = window.rootViewController,
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else { return false }
        presenter.present(dialog, animated: true)
        return true
    }

    private func show(_ error: Error) {
        let failure = error as NSError
        guard !(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) else { return }
        log.error("Page navigation failed: \(failure.domain, privacy: .public) (\(failure.code))")
        errorMessage = failure.localizedDescription
    }
}

@MainActor
private final class BrowserStore: ObservableObject {
    @Published private(set) var tabs: [BrowserTab]
    @Published private(set) var selectedTabID: UUID
    @Published private(set) var transitionDirection: TabTransitionDirection = .forward
    private var observations: [UUID: AnyCancellable] = [:]

    init() {
        let firstTab = BrowserTab()
        tabs = [firstTab]
        selectedTabID = firstTab.id
        observe(firstTab)
    }

    var selectedTab: BrowserTab {
        tabs.first(where: { $0.id == selectedTabID }) ?? tabs[0]
    }

    func select(_ tab: BrowserTab) {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == selectedTabID }),
              let targetIndex = tabs.firstIndex(where: { $0.id == tab.id }),
              currentIndex != targetIndex else { return }
        transitionDirection = targetIndex > currentIndex ? .forward : .backward
        selectedTabID = tab.id
    }

    @discardableResult
    func selectAdjacentTab(offset: Int) -> Bool {
        guard offset != 0,
              let currentIndex = tabs.firstIndex(where: { $0.id == selectedTabID }) else { return false }
        let targetIndex = currentIndex + offset
        guard tabs.indices.contains(targetIndex) else { return false }
        transitionDirection = offset > 0 ? .forward : .backward
        selectedTabID = tabs[targetIndex].id
        return true
    }

    func addTab() {
        insert(BrowserTab())
    }

    private func insert(_ tab: BrowserTab) {
        transitionDirection = .forward
        tabs.append(tab)
        observe(tab)
        selectedTabID = tab.id
    }

    func close(_ tab: BrowserTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        observations.removeValue(forKey: tab.id)
        tab.webView.stopLoading()
        if tabs.count == 1 {
            let replacement = BrowserTab()
            tabs = [replacement]
            selectedTabID = replacement.id
            observe(replacement)
            return
        }
        tabs.remove(at: index)
        if selectedTabID == tab.id {
            transitionDirection = index < tabs.count ? .forward : .backward
            selectedTabID = tabs[min(index, tabs.count - 1)].id
        }
    }

    private func observe(_ tab: BrowserTab) {
        let openerID = tab.id
        tab.openPopup = { [weak self] configuration in
            guard let self, self.selectedTabID == openerID else { return nil }
            let popup = BrowserTab(configuration: configuration)
            popup.closePopup = { [weak self, weak popup] in
                guard let self, let popup else { return }
                let wasSelected = self.selectedTabID == popup.id
                self.close(popup)
                if wasSelected, self.tabs.contains(where: { $0.id == openerID }) {
                    self.selectedTabID = openerID
                }
            }
            self.insert(popup)
            return popup.webView
        }
        observations[tab.id] = tab.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
}

private enum TabTransitionDirection {
    case forward
    case backward
}

private enum BrowserSheet: Identifiable {
    case share(URL)
    case tabs

    var id: String {
        switch self {
        case .share(let url): return "share-\(url.absoluteString)"
        case .tabs: return "tabs"
        }
    }
}

@MainActor
private struct BrowserView: View {
    @StateObject private var store = BrowserStore()
    @State private var address = ""
    @State private var addressDragOffset: CGFloat = 0
    @State private var activeSheet: BrowserSheet?
    @State private var addressSwipeToast: String?
    @State private var addressSwipeToastTask: Task<Void, Never>?
    @State private var keyboardTop: CGFloat = .greatestFiniteMagnitude
    @FocusState private var editingAddress: Bool
    @State private var addressController = AddressFieldController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selected: BrowserTab { store.selectedTab }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                tabColumn(isLandscape: geometry.size.width > geometry.size.height, geometry: geometry)
                    .id(selected.id)
                    .transition(tabTransition)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .animation(tabTransitionAnimation, value: store.selectedTabID)
            .overlay(alignment: .top) {
                if let addressSwipeToast {
                    Text(addressSwipeToast)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.black.opacity(0.72)))
                        .padding(.top, 10)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.18), value: addressSwipeToast)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onChange(of: store.selectedTabID) { _ in
            syncAddress(force: true)
        }
        .onChange(of: store.selectedTab.pageURL) { _ in
            syncAddress(force: false)
        }
        .onDisappear {
            addressSwipeToastTask?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            guard let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            keyboardTop = frame.minY
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardTop = .greatestFiniteMagnitude
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            keyboardTop = .greatestFiniteMagnitude
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .share(let url):
                ActivityView(items: [url])
            case .tabs:
                TabOverviewView(store: store)
            }
        }
    }

    private func downloadBanner(_ download: DownloadState) -> some View {
        HStack(spacing: 10) {
            switch download {
            case .running(let name, let fraction):
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 16))
                VStack(alignment: .leading, spacing: 3) {
                    Text("正在下载 \(name)")
                        .font(.footnote)
                        .lineLimit(1)
                    if let fraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
                Spacer()
                Button("取消") { selected.cancelDownload() }
                    .font(.footnote)
            case .finished(let name, let fileURL):
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundColor(.green)
                Text("已下载 \(name)")
                    .font(.footnote)
                    .lineLimit(1)
                Spacer()
                Button("打开") { activeSheet = .share(fileURL) }
                    .font(.footnote)
                Button("完成") { selected.dismissDownloadStatus() }
                    .font(.footnote)
            case .failed(let name, let message):
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 16))
                    .foregroundColor(.orange)
                Text("\(name)：\(message)")
                    .font(.footnote)
                    .lineLimit(2)
                Spacer()
                Button("关闭") { selected.dismissDownloadStatus() }
                    .font(.footnote)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemBackground))
    }

    private func tabColumn(isLandscape: Bool, geometry: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            ZStack {
                WebPage(webView: selected.webView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if selected.pageURL == nil, !selected.isLoading {
                    VStack(spacing: 8) {
                        Text("桌面浏览器").font(.title2.bold())
                        Text("默认使用电脑网站布局").foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            if let error = selected.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(.footnote)
                    Spacer()
                    Button("关闭", action: selected.clearError)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            if let download = selected.download {
                downloadBanner(download)
            }
            if selected.isLoading {
                ProgressView(value: selected.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .scaleEffect(x: 1, y: 0.5)
            } else {
                Divider()
            }
            bottomControls(isLandscape: isLandscape)
                .padding(.bottom, keyboardOverlap(in: geometry))
                .animation(.easeOut(duration: 0.22), value: keyboardTop)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tabTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .move(edge: store.transitionDirection == .forward ? .trailing : .leading),
            removal: .move(edge: store.transitionDirection == .forward ? .leading : .trailing)
        )
    }

    private var tabTransitionAnimation: Animation? {
        reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.38, dampingFraction: 0.86)
    }

    @ViewBuilder
    private func bottomControls(isLandscape: Bool) -> some View {
        if isLandscape {
            HStack(spacing: 2) {
                addressField
                reloadButton
                desktopButton
                shareButton
                addTabButton
                tabsButton
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    addressField
                    reloadButton
                }
                .padding(.horizontal, 8)
                .padding(.top, 4)
                HStack(spacing: 0) {
                    desktopButton
                    Spacer()
                    shareButton
                    Spacer()
                    addTabButton
                    Spacer()
                    tabsButton
                }
                .padding(.horizontal, 18)
            }
        }
    }

    private var addressField: some View {
        ZStack {
            if let previousURL = selected.previousURL, !editingAddress {
                historyPreview(url: previousURL, alignment: .leading)
                    .padding(.leading, 8)
            }
            if let nextURL = selected.nextURL, !editingAddress {
                historyPreview(url: nextURL, alignment: .trailing)
                    .padding(.trailing, 8)
            }
            AddressTextField(
                text: $address,
                focus: Binding(
                    get: { editingAddress },
                    set: { editingAddress = $0 }
                ),
                controller: addressController,
                placeholder: "搜索或输入网址",
                onSubmit: openAddress,
                onCancel: cancelEditing,
                onDismissKeyboard: dismissAddressKeyboard
            )
            .frame(height: 38)
            .padding(.horizontal, historyPreviewInset)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .offset(x: addressDragOffset)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.28), lineWidth: 1)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 24, coordinateSpace: .local)
                .onChanged { value in
                    guard !editingAddress else { return }
                    let horizontal = value.translation.width
                    guard abs(horizontal) > abs(value.translation.height) else { return }
                    let available = horizontal < 0 ? selected.canGoForward || selected.nextURL != nil : selected.canGoBack || selected.previousURL != nil
                    guard available else { return }
                    addressDragOffset = max(-28, min(28, horizontal * 0.18))
                }
                .onEnded { value in
                    withAnimation(.easeOut(duration: 0.18)) { addressDragOffset = 0 }
                    handleAddressSwipe(value)
                }
        )
    }

    private var historyPreviewInset: CGFloat {
        if editingAddress { return 0 }
        switch (selected.previousURL != nil, selected.nextURL != nil) {
        case (true, true): return 58
        case (true, false), (false, true): return 34
        case (false, false): return 0
        }
    }

    private func historyPreview(url: URL, alignment: Alignment) -> some View {
        let text = url.host.map { $0 + (url.path == "/" ? "" : url.path) } ?? url.absoluteString
        return Button { navigateHistory(url: url) } label: {
            Text(text)
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 44, alignment: alignment == .leading ? .leading : .trailing)
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: alignment)
        .accessibilityLabel(alignment == .leading ? "上一页" : "下一页")
    }

    private func navigateHistory(url: URL) {
        if url == selected.webView.backForwardList.backItem?.url {
            selected.webView.goBack()
        } else if url == selected.webView.backForwardList.forwardItem?.url {
            selected.webView.goForward()
        }
    }

    private var reloadButton: some View {
        Group {
            if selected.isLoading {
                browserButton("停止", icon: "xmark") { selected.webView.stopLoading() }
            } else {
                browserButton("刷新", icon: "arrow.clockwise") { selected.webView.reload() }
                    .disabled(selected.pageURL == nil)
            }
        }
    }

    private var desktopButton: some View {
        browserButton("电脑版", icon: "desktopcomputer", action: selected.loadDesktopVersion)
            .disabled(selected.pageURL == nil)
    }

    private var shareButton: some View {
        browserButton("分享", icon: "square.and.arrow.up") {
            endAddressEditing()
            if let url = selected.pageURL { activeSheet = .share(url) }
        }
        .disabled(selected.pageURL == nil)
    }

    private var addTabButton: some View {
        browserButton("新建标签页", icon: "plus") {
            endAddressEditing()
            store.addTab()
        }
    }

    private var tabsButton: some View {
        Button {
            endAddressEditing()
            activeSheet = .tabs
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 18))
                    .frame(width: 42, height: 42)
                Text("\(store.tabs.count)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor))
                    .offset(x: 6, y: -3)
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("标签页，共 \(store.tabs.count) 个")
    }

    private func browserButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .frame(width: 42, height: 42)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }

    private func openAddress() {
        guard let url = selected.open(address) else { return }
        address = url.absoluteString
        endAddressEditing()
    }

    private func cancelEditing() {
        address = selected.pageURL?.absoluteString ?? ""
        endAddressEditing()
    }

    private func dismissAddressKeyboard() {
        endAddressEditing()
    }

    private func endAddressEditing() {
        editingAddress = false
        addressController.field?.resignFirstResponder()
    }

    private func syncAddress(force: Bool) {
        guard force || !editingAddress else { return }
        if force { endAddressEditing() }
        address = selected.pageURL?.absoluteString ?? ""
    }

    private func handleAddressSwipe(_ value: DragGesture.Value) {
        guard !editingAddress else { return }
        let horizontal = value.translation.width
        let vertical = value.translation.height
        guard abs(horizontal) > 48, abs(horizontal) > abs(vertical) * 1.35 else { return }
        if horizontal < 0, selected.canGoForward {
            selected.webView.goForward()
        } else if horizontal > 0, selected.canGoBack {
            selected.webView.goBack()
        } else {
            let offset = horizontal < 0 ? 1 : -1
            if store.selectAdjacentTab(offset: offset) {
                showAddressSwipeToast(offset > 0 ? "下一标签页" : "上一标签页")
            } else {
                showAddressSwipeToast(offset > 0 ? "已是最后一个标签页" : "已是第一个标签页")
            }
        }
    }

    private func keyboardOverlap(in geometry: GeometryProxy) -> CGFloat {
        max(0, geometry.frame(in: .global).maxY - keyboardTop)
    }

    private func showAddressSwipeToast(_ message: String) {
        addressSwipeToastTask?.cancel()
        addressSwipeToast = message
        addressSwipeToastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            addressSwipeToast = nil
        }
    }
}

@MainActor
private struct TabOverviewView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                ForEach(store.tabs) { tab in
                    TabOverviewRow(
                        tab: tab,
                        isSelected: tab.id == store.selectedTabID,
                        select: {
                            store.select(tab)
                            dismiss()
                        },
                        close: { store.close(tab) }
                    )
                }
            }
            .listStyle(.plain)
            .navigationTitle("标签页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        store.addTab()
                        dismiss()
                    } label: {
                        Label("新建标签页", systemImage: "plus")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

@MainActor
private struct TabOverviewRow: View {
    @ObservedObject var tab: BrowserTab
    let isSelected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: select) {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(isSelected ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tab.pageTitle)
                            .font(.body)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        Text(tab.pageURL?.absoluteString ?? "新标签页")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭标签页：\(tab.pageTitle)")
        }
        .padding(.vertical, 4)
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

@MainActor
private final class AddressFieldController {
    weak var field: UITextField?
}

@MainActor
private struct AddressTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var focus: Bool
    let controller: AddressFieldController
    let placeholder: String
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onDismissKeyboard: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.layer.cornerRadius = 9
        field.layer.masksToBounds = true
        field.clearButtonMode = .whileEditing
        field.returnKeyType = .go
        field.keyboardType = .webSearch
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.textContentType = .URL
        field.placeholder = placeholder
        field.adjustsFontForContentSizeCategory = true
        field.font = UIFont.preferredFont(forTextStyle: .body)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        let accessory = UIToolbar()
        accessory.sizeToFit()
        accessory.items = [
            UIBarButtonItem(title: "取消", style: .plain, target: context.coordinator, action: #selector(Coordinator.accessoryCancel)),
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: "收起键盘", style: .plain, target: context.coordinator, action: #selector(Coordinator.accessoryDismiss)),
            UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
            UIBarButtonItem(title: "前往", style: .done, target: context.coordinator, action: #selector(Coordinator.accessoryGo)),
        ]
        field.inputAccessoryView = accessory
        controller.field = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        controller.field = field
        if field.text != text {
            field.text = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: AddressTextField

        init(parent: AddressTextField) {
            self.parent = parent
        }

        @objc func textChanged(_ field: UITextField) {
            if parent.text != (field.text ?? "") {
                parent.text = field.text ?? ""
            }
        }

        @objc func accessoryCancel() { parent.onCancel() }
        @objc func accessoryDismiss() { parent.onDismissKeyboard() }
        @objc func accessoryGo() { parent.onSubmit() }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.focus { parent.focus = true }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.focus { parent.focus = false }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            return true
        }

        func textFieldShouldClear(_ textField: UITextField) -> Bool {
            if parent.text != "" { parent.text = "" }
            return true
        }
    }
}
