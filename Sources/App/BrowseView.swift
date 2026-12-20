import SwiftUI
import WebKit

struct FoundStream: Identifiable, Hashable {
    let url: URL
    let page: URL?
    let pageTitle: String
    var id: String { url.absoluteString }
    var kind: String { url.path.lowercased().hasSuffix(".mpd") || url.absoluteString.lowercased().contains("mpd") ? "DASH" : "HLS" }
}

/// Watches what the page loads and picks out .m3u8 / .mpd stream addresses.
private let sniffScript = """
(function () {
  if (window.__snoopHooked) return; window.__snoopHooked = true;
  var seen = {};
  function report(u) {
    try {
      if (!u) return;
      var abs = new URL(u, location.href).href;
      if (!/\\.(m3u8|mpd)(\\?|#|$)/i.test(abs) && !/[?&](format|type)=(m3u8|mpd|hls|dash)/i.test(abs)) return;
      if (seen[abs]) return; seen[abs] = 1;
      window.webkit.messageHandlers.snoop.postMessage({ url: abs, page: location.href, title: document.title || '' });
    } catch (e) {}
  }
  var of = window.fetch;
  if (of) window.fetch = function (i, o) { try { report(typeof i === 'string' ? i : (i && i.url)); } catch (e) {} return of.apply(this, arguments); };
  var oo = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, u) { try { report(u); } catch (e) {} return oo.apply(this, arguments); };
  try { new PerformanceObserver(function (l) { l.getEntries().forEach(function (e) { report(e.name); }); }).observe({ entryTypes: ['resource'] }); } catch (e) {}
  function scanMedia() { document.querySelectorAll('video, source').forEach(function (v) { if (v.src) report(v.src); }); }
  document.addEventListener('DOMContentLoaded', scanMedia);
  setInterval(scanMedia, 3000);
})();
"""

/// Breaks the retain cycle between WKUserContentController and the model.
@MainActor
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebModel?
    init(_ target: WebModel) { self.target = target }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any], let s = dict["url"] as? String, let u = URL(string: s) else { return }
        let page = (dict["page"] as? String).flatMap(URL.init(string:))
        let title = dict["title"] as? String ?? ""
        target?.found(u, page: page, title: title)
    }
}

@MainActor
final class WebModel: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var address = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var streams: [FoundStream] = []
    private var observers: [NSKeyValueObservation] = []

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: config)
        webView.allowsBackForwardNavigationGestures = true
        super.init()

        let controller = config.userContentController
        controller.addUserScript(WKUserScript(source: sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        controller.add(WeakHandler(self), name: "snoop")
        webView.navigationDelegate = self

        observers.append(webView.observe(\.url, options: [.new]) { [weak self] _, change in
            let s = (change.newValue ?? nil)?.absoluteString ?? ""
            Task { @MainActor in self?.address = s }
        })
        observers.append(webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, change in
            let v = change.newValue ?? false
            Task { @MainActor in self?.canGoBack = v }
        })
        observers.append(webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] _, change in
            let v = change.newValue ?? false
            Task { @MainActor in self?.canGoForward = v }
        })
        observers.append(webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] _, change in
            let v = change.newValue ?? false
            Task { @MainActor in self?.isLoading = v }
        })
    }

    func go(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !t.contains("://") {
            if t.contains(".") && !t.contains(" ") { t = "https://" + t }
            else { t = "https://duckduckgo.com/?q=" + (t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t) }
        }
        guard let u = URL(string: t) else { return }
        webView.load(URLRequest(url: u))
    }

    func found(_ url: URL, page: URL?, title: String) {
        guard !streams.contains(where: { $0.url == url }) else { return }
        streams.insert(FoundStream(url: url, page: page, pageTitle: title.isEmpty ? (webView.title ?? "") : title), at: 0)
        if streams.count > 40 { streams.removeLast() }
    }

    /// Headers and cookies for requests made on behalf of this page.
    func context(for stream: FoundStream) async -> RequestContext {
        var ctx = RequestContext()
        if let ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String { ctx.userAgent = ua }
        if let page = stream.page ?? webView.url {
            ctx.referer = page.absoluteString
            if let scheme = page.scheme, let host = page.host { ctx.origin = "\(scheme)://\(host)" }
        }
        ctx.cookies = await withCheckedContinuation { cont in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        return ctx
    }

    // A stream opened directly as a page
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if let url = navigationResponse.response.url, mime.contains("mpegurl") || mime.contains("dash+xml") {
            found(url, page: url, title: url.lastPathComponent)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }
}

struct WebContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct InspectTarget: Identifiable {
    let id = UUID()
    let url: URL
    let ctx: RequestContext
    let title: String
}

struct BrowseView: View {
    @EnvironmentObject private var manager: DownloadManager
    @StateObject private var web = WebModel()
    @State private var editing = ""
    @State private var showList = false
    @State private var target: InspectTarget?
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "globe").foregroundStyle(.secondary)
                    TextField("Website or search", text: $editing)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($addressFocused)
                        .onSubmit { web.go(editing) }
                    if web.isLoading { ProgressView().controlSize(.small) }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
                .padding(.horizontal)
                .padding(.vertical, 6)

                ZStack(alignment: .bottom) {
                    WebContainer(webView: web.webView)
                    if !web.streams.isEmpty {
                        Button { showList = true } label: {
                            Label("\(web.streams.count) stream\(web.streams.count == 1 ? "" : "s") found", systemImage: "antenna.radiowaves.left.and.right")
                                .font(.headline)
                                .padding(.horizontal, 18).padding(.vertical, 11)
                                .background(Capsule().fill(Color.accentColor))
                                .foregroundStyle(.white)
                                .shadow(radius: 6)
                        }
                        .padding(.bottom, 14)
                    }
                }
            }
            .navigationBarHidden(true)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button { web.webView.goBack() } label: { Image(systemName: "chevron.backward") }.disabled(!web.canGoBack)
                    Spacer()
                    Button { web.webView.goForward() } label: { Image(systemName: "chevron.forward") }.disabled(!web.canGoForward)
                    Spacer()
                    Button { web.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                    Spacer()
                    Button { web.streams.removeAll() } label: { Image(systemName: "trash") }.disabled(web.streams.isEmpty)
                }
                .font(.title3)
                .padding(.horizontal, 28)
                .padding(.vertical, 8)
                .background(.bar)
            }
            .onChange(of: web.address) { newValue in
                if !addressFocused { editing = newValue }
            }
            .sheet(isPresented: $showList) {
                FoundList(streams: web.streams) { stream in
                    showList = false
                    Task {
                        let ctx = await web.context(for: stream)
                        target = InspectTarget(url: stream.url, ctx: ctx, title: stream.pageTitle)
                    }
                }
            }
            .sheet(item: $target) { t in
                InspectView(url: t.url, ctx: t.ctx, suggestedTitle: t.title)
                    .environmentObject(manager)
            }
        }
    }
}

struct FoundList: View {
    let streams: [FoundStream]
    let pick: (FoundStream) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(streams) { s in
                Button { pick(s) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(s.kind).font(.caption.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            Text(s.pageTitle.isEmpty ? (s.page?.host ?? "") : s.pageTitle).font(.subheadline).lineLimit(1)
                        }
                        Text(s.url.absoluteString).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                .foregroundStyle(.primary)
            }
            .navigationTitle("Streams on this page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}
