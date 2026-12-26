import AppKit

/// Generate the full reader HTML. Sanitization has already removed the article's styles and scripts.
enum ReaderTemplate {
    /// The app injects this script to load images near the viewport and scroll smoothly to internal links.
    /// Disabling page scripts also disables WebKit's native lazy loading, so the app handles it here.
    static let script = """
    (() => {
      let align = null; // Realign the restored position when images loading above it shift the content.
      const blocks = () => [...document.querySelectorAll('header, main > *, main > div > *')];
      ['wheel', 'mousedown', 'keydown'].forEach(n => addEventListener(n, () => { align = null; }, { passive: true }));
      const load = i => { if (i.dataset.rr) { i.src = 'rrimg://i/' + document.body.dataset.token + '/' + i.dataset.rr; delete i.dataset.rr; } };
      const ob = new IntersectionObserver(es => es.forEach(e => { if (e.isIntersecting) { ob.unobserve(e.target); load(e.target); } }), { rootMargin: '1200px 0px' });
      document.querySelectorAll('img[data-rr]').forEach(i => {
        i.addEventListener('load', () => { i.classList.add('ok'); if (align) align(); });
        i.addEventListener('error', () => { const s = document.createElement('span'); s.className = 'noimg'; s.textContent = i.alt ? 'Image unavailable: ' + i.alt : 'Image unavailable'; i.replaceWith(s); });
        i.dataset.i = i.dataset.rr;
        ob.observe(i);
      });
      window.mf = {
        // Track the paragraph and fractional offset within it to keep the same text in view after font size changes.
        where: () => { const i = blocks().findIndex(e => e.getBoundingClientRect().bottom > 0); if (i < 0) return [0, 0]; const r = blocks()[i].getBoundingClientRect(); return [i, r.top / Math.max(1, r.height)]; },
        restore: (i, f) => { const e = blocks()[i]; if (!e) return; align = () => { const r = e.getBoundingClientRect(); document.scrollingElement.scrollTop += r.top - f * r.height; }; align(); setTimeout(() => { align = null; }, 5000); },
        page: d => { align = null; const e = document.scrollingElement, end = e.scrollTop + innerHeight >= e.scrollHeight - 4; if (d > 0 && end) return true; e.scrollBy({ top: d * (innerHeight - 70), behavior: 'smooth' }); return false; },
        line: d => { align = null; document.scrollingElement.scrollBy({ top: d * 60 }); },
        jump: id => { const t = document.getElementById(id); if (t) t.scrollIntoView({ behavior: 'smooth' }); },
        hit: (x, y) => { const e = document.elementFromPoint(x, y), a = e && e.closest('a[href]'), m = e && e.closest('img'); return { link: a ? a.getAttribute('href') : '', image: m && m.dataset.i ? m.dataset.i : '' }; }
      };
    })();
    """

    static func html(_ a: ArticleRow, _ c: HTMLSanitizer.Output, source: String, token: String, nonce: String,
                     firstSeen: Bool = false) -> String {
        let esc = HTMLText.escape
        let date = (firstSeen ? "First seen " : "") + TimeText.full.string(from: Date(a.date))
        let byline = [source, a.author.flatMap { $0 == source ? nil : "by \($0)" }, date].compactMap { $0?.nonEmpty }.map(esc).joined(separator: " <i>•</i> ")
        let cjk = c.cjkRatio > 0.25
        let family = Settings.serif ? "CJK, ui-serif, Georgia, serif" : "-apple-system, 'PingFang SC', sans-serif"
        let size = Settings.fontSize
        let plainLength = HTMLText.extract(c.html).text.count
        let body = c.html.trimmed.isEmpty ? "<p class=\"none\">This feed doesn't include the article text.</p>" : c.html
        let visit = a.url.map { "<p class=\"visit\"><a class=\"\(plainLength < 400 ? "main" : "")\" href=\"\(esc($0))\">Visit Website</a></p>" } ?? ""
        let title = a.url.map { "<a href=\"\(esc($0))\">\(esc(a.title))</a>" } ?? esc(a.title)
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src rrimg: data:; style-src 'nonce-\(nonce)'">
        <meta name="referrer" content="no-referrer"><meta name="color-scheme" content="light dark">
        <style nonce="\(nonce)">
        /* Use PingFang for Chinese text even when the system serif font would select Songti. */
        @font-face{font-family:CJK;src:local('PingFangSC-Regular');unicode-range:U+2E80-9FFF,U+F900-FAFF,U+FE30-FE4F,U+FF00-FFEF,U+20000-323AF}
        @font-face{font-family:CJK;font-weight:600 900;src:local('PingFangSC-Semibold');unicode-range:U+2E80-9FFF,U+F900-FAFF,U+FE30-FE4F,U+FF00-FFEF,U+20000-323AF}
        :root{--bg:#fff;--fg:#333;--dim:#757575;--line:#e6e6e6;--soft:#f5f6f7;--accent:#1f9d40}
        @media(prefers-color-scheme:dark){:root{--bg:#17181a;--fg:#d9dadd;--dim:#9b9ea3;--line:#303236;--soft:#212326;--accent:#4fd071}}
        *{box-sizing:border-box}
        html{background:var(--bg);-webkit-text-size-adjust:none}
        body{margin:0 auto;padding:40px 32px 96px;max-width:712px;color:var(--fg);font:\(size)px/\(cjk ? "1.8" : "1.69") \(family);overflow-wrap:break-word}
        header{font-family:-apple-system,'PingFang SC',sans-serif;margin-bottom:28px}
        h1{font-size:\(size + 10)px;line-height:1.25;font-weight:650;letter-spacing:-.4px;margin:0 0 10px}
        h1 a{color:inherit;text-decoration:none}
        .by{color:var(--dim);font-size:13px;line-height:1.5}.by i{font-style:normal;opacity:.6;margin:0 2px}
        main h1,main h2{font-size:1.35em}main h3{font-size:1.18em}main h4,main h5,main h6{font-size:1em}
        main h1,main h2,main h3,main h4,main h5,main h6{font-family:-apple-system,'PingFang SC',sans-serif;line-height:1.35;margin:1.6em 0 .6em}
        p,ul,ol,dl,blockquote,pre,figure,.scroll{margin:0 0 1em}
        a{color:var(--accent);text-decoration:none}a:hover{text-decoration:underline}
        img{max-width:100%;height:auto;border-radius:6px;vertical-align:middle}
        img.emoji{display:inline;height:1.15em;width:auto;margin:0;border-radius:0;vertical-align:-.2em;background:none!important}
        img.unsized[data-rr],img.unsized:not(.ok){min-height:24px}
        img[data-rr],img:not(.ok)[data-i]{background:var(--soft)}
        main>img:not(.emoji),main>a>img:not(.emoji){display:block;margin:0 auto 1em}figure img{display:block}figcaption{color:var(--dim);font-size:.82em;line-height:1.5;margin-top:.6em}
        blockquote{border-left:3px solid var(--line);padding:0 0 0 18px;color:var(--dim)}
        pre,code,kbd,samp{font-family:ui-monospace,'SF Mono',Menlo,'PingFang SC',monospace;font-size:.84em}
        pre{background:var(--soft);border-radius:6px;padding:14px 16px;overflow-x:auto;line-height:1.55;white-space:pre}
        pre code{font-size:1em;background:none;padding:0}code{background:var(--soft);border-radius:4px;padding:.12em .35em}
        .scroll{overflow-x:auto}table{border-collapse:collapse;font-size:.88em;line-height:1.5}
        td,th{border:1px solid var(--line);padding:6px 10px;text-align:left;vertical-align:top}th{background:var(--soft)}
        .al-center{text-align:center}.al-right{text-align:right}hr{border:0;border-top:1px solid var(--line);margin:2em 0}
        .embed a,.visit a{display:inline-block;border:1px solid var(--line);border-radius:6px;padding:8px 16px;font:500 13px/1.4 -apple-system,sans-serif;color:var(--fg)}
        .visit{margin-top:36px}.visit a.main{background:#2bb24c;border-color:#2bb24c;color:#fff}
        .noimg{display:inline-block;color:var(--dim);background:var(--soft);border-radius:6px;padding:8px 12px;font:12px/1.4 -apple-system,sans-serif}
        .none{color:var(--dim)}
        </style></head><body data-token="\(token)">
        <header><h1>\(title)</h1><div class="by">\(byline)</div></header><main>\(body)</main>\(visit)</body></html>
        """
    }
}
