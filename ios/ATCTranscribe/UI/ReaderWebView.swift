import SwiftUI
import WebKit

/// A web view for reference text stored on the device — the AIM's HTML pages and FAR sections —
/// styled with the app's palette, which is injected at load time so a theme change never needs a
/// re-download.
///
/// WHY A WEB VIEW. The AIM's tables have captions, spanning header cells and multi-paragraph cells;
/// its figures are images inside numbered `<figure>`s; FAR tables span columns. Rebuilding that in
/// SwiftUI would be a second, worse HTML renderer. The content is the FAA's and eCFR's own markup,
/// read from local files only: nothing is fetched from the network while reading.
@MainActor
final class ReaderWebController: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    fileprivate(set) weak var web: WKWebView?
    /// The paragraph at the top of the view (an AIM paragraph number), updated as the reader scrolls.
    @Published private(set) var anchor: String?
    /// The page file being shown ("chap6_section_4.html").
    @Published private(set) var file: String?

    /// Applied when the next load finishes: scroll to an anchor, mark search matches.
    private var pending: (anchor: String?, highlight: String?)?
    private var queued: (URL, URL, String?, String?)?
    var onExternalLink: ((URL) -> Void)?

    /// Shows a local file, scrolled to `anchor` (an element id) with `highlight` marked.
    func load(_ file: URL, readAccess: URL, anchor: String? = nil, highlight: String? = nil) {
        guard let web else { queued = (file, readAccess, anchor, highlight); return }
        if web.url?.standardizedFileURL.path == file.standardizedFileURL.path, !web.isLoading {
            // Same page: no reload, just move.
            apply(anchor: anchor, highlight: highlight)
            return
        }
        pending = (anchor, highlight)
        web.loadFileURL(file, allowingReadAccessTo: readAccess)
    }

    fileprivate func attach(_ w: WKWebView) {
        web = w
        if let q = queued { queued = nil; load(q.0, readAccess: q.1, anchor: q.2, highlight: q.3) }
    }

    /// The paragraph at the top of the view right now.
    func currentAnchor() async -> String? {
        guard let web else { return anchor }
        let v = try? await web.evaluateJavaScript("window.obelisk ? obelisk.anchor() : ''")
        let s = v as? String
        return (s?.isEmpty ?? true) ? anchor : s
    }

    func find() { web?.findInteraction?.presentFindNavigator(showingReplace: false) }

    private func apply(anchor: String?, highlight: String?) {
        let a = Self.jsString(anchor ?? ""), h = Self.jsString(highlight ?? "")
        web?.evaluateJavaScript("window.obelisk && obelisk.go(\(a), \(h));", completionHandler: nil)
    }

    private static func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let arr = String(decoding: data, as: UTF8.self)
        return String(arr.dropFirst().dropLast())
    }

    // MARK: WKScriptMessageHandler

    nonisolated func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        let body = m.body as? String
        Task { @MainActor in
            if let body, !body.isEmpty, body != self.anchor { self.anchor = body }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.isFileURL {
            // Only pages that exist locally (the FAA's index and chapter pages are not stored).
            guard FileManager.default.fileExists(atPath: url.path) else { return .cancel }
            return .allow
        }
        if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme ?? "") {
            onExternalLink?(url)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        file = webView.url?.lastPathComponent
        let p = pending ?? (webView.url?.fragment, nil)
        pending = nil
        apply(anchor: p.anchor, highlight: p.highlight)
    }
}

struct ReaderWebView: UIViewRepresentable {
    let controller: ReaderWebController
    let palette: Palette
    let theme: AppTheme

    func makeUIView(context: Context) -> WKWebView {
        let ucc = WKUserContentController()
        ucc.add(WeakHandler(controller), name: "anchor")
        let cfg = WKWebViewConfiguration()
        cfg.userContentController = ucc
        cfg.dataDetectorTypes = []
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.isOpaque = false
        w.backgroundColor = UIColor(palette.bg)
        w.scrollView.backgroundColor = UIColor(palette.bg)
        w.isFindInteractionEnabled = true
        w.allowsBackForwardNavigationGestures = true
        w.navigationDelegate = controller
        context.coordinator.css = css
        installCSS(w)
        controller.attach(w)
        return w
    }

    func updateUIView(_ w: WKWebView, context: Context) {
        let c = css
        guard c != context.coordinator.css else { return }
        context.coordinator.css = c
        w.backgroundColor = UIColor(palette.bg)
        w.scrollView.backgroundColor = UIColor(palette.bg)
        installCSS(w)
        w.evaluateJavaScript("window.obelisk && obelisk.style(\(Self.js(c)));", completionHandler: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var css = "" }

    /// The stylesheet rides in a user script so every page load gets it before first paint.
    private func installCSS(_ w: WKWebView) {
        let ucc = w.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: "window.__obeliskCSS = \(Self.js(css));",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    private static func js(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }

    /// Theme → CSS. Figures sit on white cards: the FAA draws them black-on-white, and inverting a
    /// diagram would change what its colors mean. Night mode dims them instead of glaring.
    var css: String {
        let p = palette
        let dark = theme != .day
        return """
        :root { color-scheme: \(dark ? "dark" : "light"); }
        html { -webkit-text-size-adjust: 100%; }
        body { background: \(p.bg.css); color: \(p.text.css); font: -apple-system-body; line-height: 1.45;
               margin: 0 auto; padding: 12px 16px 48px; max-width: 760px; word-wrap: break-word; }
        a { color: \(p.accent.css); text-decoration: none; }
        h1.chapter-title { font-size: .8em; color: \(p.textDim.css); text-transform: uppercase; letter-spacing: .05em;
                           text-align: left !important; margin: 4px 0 2px; font-weight: 600; }
        h2.section-title, h1.topictitle1, h2.sectiontitle, .doc-title { font-size: 1.3em; text-align: left !important;
                           margin: 2px 0 14px; font-weight: 700; }
        h3 { font-size: 1.1em; }
        h4.paragraph-title { font-size: 1.05em; color: \(p.accent.css); margin: 24px 0 8px; scroll-margin-top: 6px; }
        h5 { font-size: 1em; margin: 16px 0 6px; }
        .doc-label { font: 600 1.05em ui-monospace, Menlo, monospace; color: \(p.accent.css); margin-top: 4px; }
        ol, ul { padding-left: 1.4em; } li { margin: 6px 0; }
        \(AIMListStyle.css)
        p { margin: 8px 0; }
        p.lvl2 { margin-left: 1.2em; } p.lvl3 { margin-left: 2.4em; } p.lvl4 { margin-left: 3.6em; } p.lvl5 { margin-left: 4.8em; }
        aside.note-box, .note, .example-box { background: \(p.surface.css); border-left: 3px solid \(p.accent.css);
                           padding: 8px 12px; margin: 10px 0; border-radius: 6px; }
        .block-title { font-weight: 700; margin: 0 0 4px; font-size: .85em; color: \(p.textDim.css); }
        blockquote { margin: 10px 0; padding-left: 12px; border-left: 2px solid \(p.border.css); }
        .table-scroll-box { overflow-x: auto; margin: 12px 0; border: 1px solid \(p.border.css); border-radius: 8px; }
        table { border-collapse: collapse; width: 100%; font-size: .9em; }
        caption { caption-side: top; text-align: left; padding: 8px 10px; font-weight: 600; }
        .tbl-number, .fig-number { color: \(p.accent.css); margin-right: .5em; font-weight: 700; }
        th, td { border: 1px solid \(p.border.css); padding: 6px 8px; vertical-align: top; text-align: left; }
        th { background: \(p.surfaceAlt.css); }
        td p, th p { margin: 0 0 4px; }
        tr:has(> td:first-child:empty) > td { border-top-style: hidden; }  /* hidden beats the row above in the collapsing model */
        .align-center { text-align: center; }
        figure { margin: 16px 0; }
        figcaption { font-weight: 600; margin-bottom: 6px; }
        img { max-width: 100%; height: auto; background: #fff; border-radius: 6px; padding: 4px; box-sizing: border-box;
              \(theme == .night ? "filter: brightness(.55);" : "") }
        mark { background: \(p.accentMuted.css); color: \(p.text.css); border-radius: 2px; box-shadow: 0 0 0 1px \(p.accent.css); }
        .pager { display: flex; justify-content: space-between; gap: 12px; margin-top: 32px; padding-top: 12px;
                 border-top: 1px solid \(p.hairline.css); font-size: .9em; }
        .pager .next { text-align: right; margin-left: auto; }
        @media (max-width: 500px) {
          table { font-size: .8em; } th, td { padding: 4px 5px; }
          li .table-scroll-box, li figure { margin-left: -1.4em; }
          li li .table-scroll-box, li li figure { margin-left: -2.8em; }
        }
        .doc-footer { color: \(p.textDim.css); font-size: .8em; margin-top: 24px; }
        """
    }

    /// Page behaviour: styling, "which paragraph am I on", jump-to-anchor, search marks.
    static let script = """
    (function () {
      if (window.obelisk) return;
      const st = document.createElement('style'); st.id = 'obelisk-style';
      st.textContent = window.__obeliskCSS || ''; document.head.appendChild(st);
      function heads() { return Array.from(document.querySelectorAll('h4.paragraph-title[id], [data-anchor]')); }
      function anchor() {
        const hs = heads(); if (!hs.length) return '';
        let cur = hs[0];
        for (const h of hs) { if (h.getBoundingClientRect().top <= 90) cur = h; else break; }
        return cur.id || cur.getAttribute('data-anchor') || '';
      }
      function clearMarks() {
        document.querySelectorAll('mark.obelisk').forEach(m => m.replaceWith(document.createTextNode(m.textContent)));
        document.body.normalize();
      }
      function mark(q) {
        clearMarks(); if (!q) return [];
        const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
        const nodes = []; while (w.nextNode()) nodes.push(w.currentNode);
        const ql = q.toLowerCase(), out = [];
        for (const n of nodes) {
          if (n.parentElement && n.parentElement.closest('script,style,.pager')) continue;
          let t = n.textContent, i = t.toLowerCase().indexOf(ql), node = n;
          while (i >= 0) {
            const after = node.splitText(i); const rest = after.splitText(q.length);
            const m = document.createElement('mark'); m.className = 'obelisk'; m.textContent = after.textContent;
            after.replaceWith(m); out.push(m); node = rest; t = node.textContent; i = t.toLowerCase().indexOf(ql);
          }
        }
        return out;
      }
      function go(id, q) {
        const target = id ? document.getElementById(id) : null;
        const marks = mark(q);
        let el = target;
        if (marks.length) {
          const after = target ? marks.find(m => target.compareDocumentPosition(m) & Node.DOCUMENT_POSITION_FOLLOWING) : marks[0];
          el = after || marks[0];
          el.scrollIntoView({ block: 'center' });
        } else if (el) { el.scrollIntoView({ block: 'start' }); }
        report();
      }
      let last = '', timer = null;
      function report() {
        const a = anchor();
        if (a !== last) { last = a; try { webkit.messageHandlers.anchor.postMessage(a); } catch (e) {} }
      }
      window.addEventListener('scroll', () => { if (timer) return; timer = setTimeout(() => { timer = null; report(); }, 150); }, { passive: true });
      window.obelisk = { anchor, go, style: (c) => { st.textContent = c; } };
      report();
    })();
    """
}

/// `WKUserContentController` retains its handlers; this keeps it from retaining the controller.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: ReaderWebController?
    init(_ t: ReaderWebController) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(c, didReceive: m)
    }
}

extension Color {
    /// "#RRGGBB" / "rgba(…)" for CSS.
    var css: String {
        let ui = UIColor(self)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        let c = { (v: CGFloat) in Int((max(0, min(1, v)) * 255).rounded()) }
        return a >= 0.999 ? String(format: "#%02X%02X%02X", c(r), c(g), c(b))
                          : "rgba(\(c(r)),\(c(g)),\(c(b)),\(String(format: "%.2f", a)))"
    }
}

/// The AIM's own paragraph lettering: a. → 1. → (a) → (1) → [a] → [1], and plain 1. 2. inside notes and
/// examples. The FAA's web edition marks its lists 1. → a. → i. instead, so left alone the text view would
/// give a pilot "6-3-5 paragraph 1" for what the published AIM calls 6-3-5a. Checked item by item against
/// the PDF (2026-12-29, Change 3).
enum AIMListStyle {
    static let css = """
        @counter-style aim-pa { system: extends lower-alpha; prefix: "("; suffix: ") "; }
        @counter-style aim-p1 { system: extends decimal; prefix: "("; suffix: ") "; }
        @counter-style aim-ba { system: extends lower-alpha; prefix: "["; suffix: "] "; }
        @counter-style aim-b1 { system: extends decimal; prefix: "["; suffix: "] "; }
        ol.ol { list-style-type: lower-alpha; }
        ol.ol ol.ol { list-style-type: decimal; }
        ol.ol ol.ol ol.ol { list-style-type: aim-pa; }
        ol.ol ol.ol ol.ol ol.ol { list-style-type: aim-p1; }
        ol.ol ol.ol ol.ol ol.ol ol.ol { list-style-type: aim-ba; }
        ol.ol ol.ol ol.ol ol.ol ol.ol ol.ol { list-style-type: aim-b1; }
        body aside ol.ol.ol.ol.ol.ol.ol { list-style-type: decimal; }
        ol.ol.authored-marker { list-style-type: none !important; padding-left: 0; }  /* carries its own "2." */
        """
}
