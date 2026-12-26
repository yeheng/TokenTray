import AppKit
import WebKit

private struct StoredCookie: Encodable {
    let name, value, domain, path: String
    let secure, http_only: Bool
    let expires_at: Int64?
}

final class BrowserLogin: NSObject, NSWindowDelegate, WKHTTPCookieStoreObserver, WKNavigationDelegate {
    private let source: Snapshot.Source
    private unowned let tray: Tray
    private let onFinish: (Bool) -> Void
    private let loginURL: URL
    private let window: NSWindow
    private let webView: WKWebView
    private let store: WKHTTPCookieStore
    private var finished = false

    init?(tray: Tray, source: Snapshot.Source, onFinish: @escaping (Bool) -> Void) {
        guard let url = source.loginUrl.flatMap({ URL(string: $0) }), url.scheme == "https" else {
            return nil
        }
        self.source = source
        self.tray = tray
        self.onFinish = onFinish
        loginURL = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistent()
        store = configuration.websiteDataStore.httpCookieStore
        let frame = NSRect(x: 0, y: 0, width: 960, height: 680)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        webView = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: configuration)
        super.init()
        window.title = source.label
        window.delegate = self
        window.contentView = webView
        window.center()
        webView.navigationDelegate = self
    }

    func open() {
        store.add(self)
        webView.load(URLRequest(url: loginURL))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let address = webView.url?.absoluteString { window.title = address }
    }

    func cookiesDidChange(in cookiesStore: WKHTTPCookieStore) {
        guard !finished else { return }
        cookiesStore.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
                guard let self, !self.finished, let json = Self.encode(cookies, domains: self.source.loginDomains ?? []),
                      self.tray.acceptSession(source: self.source.id, cookies: json) else { return }
                self.finish(true)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !finished else { return }
        store.remove(self)
        store.getAllCookies { [weak self] cookies in
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                var ok = false
                if let json = Self.encode(cookies, domains: self.source.loginDomains ?? []) {
                    ok = self.tray.acceptSession(source: self.source.id, cookies: json)
                }
                self.finish(ok)
            }
        }
    }

    private func finish(_ success: Bool) {
        guard !finished else { return }
        finished = true
        store.remove(self)
        window.delegate = nil
        window.close()
        onFinish(success)
    }

    func cancel() { finish(false) }

    static func encode(_ cookies: [HTTPCookie], domains: [String]) -> String? {
        let items = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().drop(while: { $0 == "." })
            return domains.contains { domain == $0 || domain.hasSuffix("." + $0) }
        }.map { cookie in
            StoredCookie(
                name: cookie.name,
                value: cookie.value,
                domain: cookie.domain,
                path: cookie.path.isEmpty ? "/" : cookie.path,
                secure: cookie.isSecure,
                http_only: cookie.isHTTPOnly,
                expires_at: cookie.expiresDate.map { Int64($0.timeIntervalSince1970 * 1000) }
            )
        }
        guard !items.isEmpty, let data = try? JSONEncoder().encode(items) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
