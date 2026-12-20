import Foundation

public enum SemanticScript {
    /// Clean JS IIFE that works in both Lightpanda (V8 headless, simplified layout) and WKWebView (JSC).
    /// Returns JSON.stringify({title, url, nodes, markdown, rawHTMLLength}).
    public static let extractScript: String = #"""
(() => {
  const MAX_NODES = 200;
  const cleanText = (s) => (s || '').replace(/\s+/g, ' ').trim();

  let hasLayout = false;
  try {
    if (document.body && typeof document.body.getBoundingClientRect === 'function') {
      const br = document.body.getBoundingClientRect();
      hasLayout = br && (br.width > 0 || br.height > 0);
    }
  } catch (_) {}

  const isVisible = (el) => {
    if (!el || el.nodeType !== 1) return false;
    if (el.hidden) return false;
    const tag = (el.tagName || '').toLowerCase();
    if (tag === 'input' && (el.type || '').toLowerCase() === 'hidden') return false;
    try {
      if (typeof window.getComputedStyle === 'function') {
        const st = window.getComputedStyle(el);
        if (st && (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0')) {
          return false;
        }
      }
    } catch (_) {}
    if (hasLayout && typeof el.getBoundingClientRect === 'function') {
      try {
        const r = el.getBoundingClientRect();
        if (r && r.width === 0 && r.height === 0) return false;
      } catch (_) {}
    }
    return true;
  };

  const buildSelector = (el) => {
    const tag = (el.tagName || '').toLowerCase();
    if (el.id) return '#' + el.id;
    const name = el.getAttribute && el.getAttribute('name');
    if (name) return tag + '[name="' + name.replace(/"/g, '\\"') + '"]';
    if (tag === 'a') {
      const href = el.getAttribute && el.getAttribute('href');
      if (href) return 'a[href="' + href.slice(0, 80).replace(/"/g, '\\"') + '"]';
    }
    return tag;
  };

  const roleFor = (el) => {
    const explicit = el.getAttribute && el.getAttribute('role');
    if (explicit) return explicit.toLowerCase();
    const tag = (el.tagName || '').toLowerCase();
    if (tag === 'a') return 'link';
    if (tag === 'button') return 'button';
    if (tag === 'textarea') return 'textbox';
    if (tag === 'select') return 'combobox';
    if (tag === 'input') {
      const t = (el.getAttribute('type') || 'text').toLowerCase();
      if (t === 'submit' || t === 'button' || t === 'reset') return 'button';
      if (t === 'checkbox') return 'checkbox';
      if (t === 'radio') return 'radio';
      return 'textbox';
    }
    return 'generic';
  };

  const labelFor = (el, tag) => {
    const aria = el.getAttribute && el.getAttribute('aria-label');
    if (aria && cleanText(aria)) return cleanText(aria);
    if (el.id) {
      try {
        const lbl = document.querySelector('label[for="' + el.id.replace(/"/g, '\\"') + '"]');
        if (lbl && cleanText(lbl.textContent)) return cleanText(lbl.textContent);
      } catch (_) {}
    }
    const text = cleanText(el.innerText || el.textContent || '');
    if (text && (tag === 'a' || tag === 'button' || el.getAttribute('role'))) return text;
    const ph = el.getAttribute && el.getAttribute('placeholder');
    if (ph && cleanText(ph)) return cleanText(ph);
    const title = el.getAttribute && el.getAttribute('title');
    if (title && cleanText(title)) return cleanText(title);
    const val = el.value;
    if (tag === 'input' && val && ['submit', 'button', 'reset'].includes((el.getAttribute('type') || '').toLowerCase())) {
      return cleanText(String(val));
    }
    const nameAttr = el.getAttribute && el.getAttribute('name');
    if (nameAttr) return nameAttr;
    return text;
  };

  const selectorQuery = [
    'a[href]',
    'button',
    'input:not([type="hidden"])',
    'textarea',
    'select',
    '[role="button"]',
    '[role="link"]',
    '[role="textbox"]',
    '[role="checkbox"]',
    '[role="radio"]',
    '[role="tab"]',
    '[contenteditable="true"]'
  ].join(',');

  let mainRoot = null;
  try {
    mainRoot = document.querySelector('main, article, [role="main"]');
  } catch (_) {}

  const nodes = [];
  const seen = new Set();
  let refCounter = 1;

  const collectFrom = (root) => {
    if (!root || typeof root.querySelectorAll !== 'function') return;
    const candidates = root.querySelectorAll(selectorQuery);
    for (let i = 0; i < candidates.length && nodes.length < MAX_NODES; i++) {
      const el = candidates[i];
      if (seen.has(el) || !isVisible(el)) continue;
      seen.add(el);

      const tag = (el.tagName || '').toLowerCase();
      const role = roleFor(el);
      const name = labelFor(el, tag).slice(0, 160);
      let href = null;
      if (tag === 'a') {
        const rawHref = el.href || (el.getAttribute && el.getAttribute('href')) || '';
        if (rawHref && !rawHref.toLowerCase().startsWith('javascript:')) {
          href = rawHref;
        }
      }
      if (tag === 'a' && !name && !href) continue;

      const ref = 'e' + (refCounter++);
      try { el.setAttribute('data-slim-ref', ref); } catch (_) {}

      let value = null;
      if (tag === 'input' || tag === 'textarea') {
        const t = (el.getAttribute('type') || 'text').toLowerCase();
        if (t !== 'password' && el.value !== undefined && el.value !== '') {
          value = String(el.value).slice(0, 200);
        }
      } else if (tag === 'select') {
        try {
          const opt = el.options && el.selectedIndex >= 0 ? el.options[el.selectedIndex] : null;
          value = opt ? cleanText(opt.textContent || opt.value) : (el.value || null);
        } catch (_) {}
      }

      const placeholder = (el.getAttribute && el.getAttribute('placeholder')) || null;
      const inputType = tag === 'input' ? (el.getAttribute('type') || 'text').toLowerCase() : null;
      const checked = (tag === 'input' && (inputType === 'checkbox' || inputType === 'radio')) ? !!el.checked : null;
      const disabled = el.disabled ? true : null;

      let region = null;
      let color = null;
      try {
        const r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
        const vw = window.innerWidth || 1280;
        const vh = window.innerHeight || 800;
        if (r && (r.width > 0 || r.height > 0)) {
          const cx = (r.left + r.width * 0.5) / vw;
          const cy = (r.top + r.height * 0.5) / vh;
          const v = cy < 0.33 ? 'top' : (cy > 0.67 ? 'bottom' : 'middle');
          const h = cx < 0.33 ? 'left' : (cx > 0.67 ? 'right' : 'center');
          region = (v === 'middle' && h === 'center') ? 'center' : (v + '-' + h);
        }
        const cs = window.getComputedStyle ? window.getComputedStyle(el) : null;
        if (cs) {
          const pick = (s) => {
            if (!s || s === 'transparent' || s === 'rgba(0, 0, 0, 0)') return null;
            const m = s.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)(?:,\s*([\d.]+))?/);
            if (!m) return null;
            if (m[4] !== undefined && parseFloat(m[4]) < 0.15) return null;
            return [+m[1], +m[2], +m[3]];
          };
          const rgb = pick(cs.backgroundColor) || pick(cs.borderColor) || pick(cs.color);
          if (rgb) {
            const [R, G, B] = rgb.map(x => x / 255);
            const max = Math.max(R, G, B), min = Math.min(R, G, B), d = max - min;
            const l = (max + min) / 2;
            const s = d === 0 ? 0 : d / (1 - Math.abs(2 * l - 1));
            if (s < 0.16) {
              color = l < 0.2 ? 'black' : (l > 0.85 ? 'white' : 'gray');
            } else {
              let hue = max === R ? ((G - B) / d + (G < B ? 6 : 0)) : (max === G ? ((B - R) / d + 2) : ((R - G) / d + 4));
              hue *= 60;
              if (hue < 18 || hue >= 340) color = 'red';
              else if (hue < 45) color = 'orange';
              else if (hue < 72) color = 'yellow';
              else if (hue < 165) color = 'green';
              else if (hue < 255) color = 'blue';
              else color = 'purple';
            }
          }
        }
      } catch (_) {}

      nodes.push({
        ref,
        role,
        name,
        tag,
        value,
        href,
        placeholder,
        inputType,
        checked,
        disabled,
        selector: buildSelector(el),
        region,
        color
      });
    }
  };

  try {
    if (mainRoot) {
      collectFrom(mainRoot);
    }
    collectFrom(document);
  } catch (_) {}

  // Extract clean readable markdown from body
  const skipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'TEMPLATE', 'IFRAME']);
  const mdLines = [];
  const pushLine = (line) => {
    const t = cleanText(line);
    if (!t) return;
    if (mdLines.length === 0 || mdLines[mdLines.length - 1] !== t) {
      mdLines.push(t);
    }
  };

  const walk = (node) => {
    if (!node || mdLines.length > 400) return;
    if (node.nodeType !== 1) return;
    const tag = node.tagName || '';
    if (skipTags.has(tag)) return;
    if (node.hidden) return;

    if (/^H[1-6]$/.test(tag)) {
      const level = parseInt(tag.charAt(1), 10);
      const txt = cleanText(node.textContent || '');
      if (txt) mdLines.push('#'.repeat(level) + ' ' + txt);
      return;
    }
    if (tag === 'PRE') {
      const code = (node.textContent || '').trim();
      if (code) mdLines.push('```\n' + code.slice(0, 1200) + '\n```');
      return;
    }
    if (tag === 'LI') {
      const txt = cleanText(node.textContent || '');
      if (txt) mdLines.push('- ' + txt);
      return;
    }
    if (tag === 'P' || tag === 'BLOCKQUOTE') {
      const txt = cleanText(node.textContent || '');
      if (txt) mdLines.push(tag === 'BLOCKQUOTE' ? '> ' + txt : txt);
      return;
    }

    const children = node.children || [];
    if (children.length === 0) {
      const txt = cleanText(node.textContent || '');
      if (txt) pushLine(txt);
    } else {
      for (let i = 0; i < children.length; i++) {
        walk(children[i]);
      }
    }
  };

  let markdown = '';
  try {
    const mainTextLen = mainRoot ? cleanText(mainRoot.innerText || mainRoot.textContent || '').length : 0;
    const mdRoot = (mainRoot && mainTextLen > 120) ? mainRoot : document.body;
    if (mdRoot) {
      walk(mdRoot);
      markdown = mdLines.join('\n');
      if (!markdown) {
        markdown = cleanText(mdRoot.innerText || mdRoot.textContent || '').slice(0, 12000);
      }
    }
  } catch (_) {}

  let rawHTMLLength = 0;
  try {
    rawHTMLLength = (document.documentElement && document.documentElement.outerHTML)
      ? document.documentElement.outerHTML.length
      : 0;
  } catch (_) {}

  return JSON.stringify({
    title: cleanText(document.title || ''),
    url: String(window.location ? window.location.href : ''),
    nodes,
    markdown,
    rawHTMLLength
  });
})();
"""#

    /// JS IIFE performing a page action and returning JSON.stringify({ok, message}).
    public static func actionScript(
        kind: PageActionKind,
        ref: String?,
        text: String?,
        submit: Bool,
        direction: String?
    ) -> String {
        let kindJS = jsString(kind.rawValue)
        let refJS = ref.map(jsString) ?? "null"
        let textJS = text.map(jsString) ?? "null"
        let submitJS = submit ? "true" : "false"
        let dirJS = direction.map(jsString) ?? "null"

        return """
(() => {
  const kind = \(kindJS);
  const ref = \(refJS);
  const text = \(textJS);
  const submit = \(submitJS);
  const direction = \(dirJS);

  const findEl = (r) => {
    if (!r) return null;
    return document.querySelector('[data-slim-ref="' + r.replace(/"/g, '\\\\"') + '"]');
  };

  const setNativeValue = (el, val) => {
    const tag = (el.tagName || '').toLowerCase();
    const proto = tag === 'textarea'
      ? (window.HTMLTextAreaElement && window.HTMLTextAreaElement.prototype)
      : (window.HTMLInputElement && window.HTMLInputElement.prototype);
    const desc = proto && Object.getOwnPropertyDescriptor(proto, 'value');
    if (desc && typeof desc.set === 'function') {
      desc.set.call(el, val);
    } else {
      el.value = val;
    }
  };

  try {
    if (kind === 'back') {
      window.history.back();
      return JSON.stringify({ ok: true, message: 'Navigated back' });
    }
    if (kind === 'forward') {
      window.history.forward();
      return JSON.stringify({ ok: true, message: 'Navigated forward' });
    }
    if (kind === 'reload') {
      window.location.reload();
      return JSON.stringify({ ok: true, message: 'Reloaded page' });
    }
    if (kind === 'scroll') {
      const dir = (direction || 'down').toLowerCase();
      const vh = window.innerHeight || 800;
      if (dir === 'top') window.scrollTo(0, 0);
      else if (dir === 'bottom') window.scrollTo(0, document.body ? document.body.scrollHeight : 10000);
      else if (dir === 'up') window.scrollBy(0, -Math.round(vh * 0.8));
      else window.scrollBy(0, Math.round(vh * 0.8));
      return JSON.stringify({ ok: true, message: 'Scrolled ' + dir });
    }

    const el = findEl(ref);
    if (!el) {
      return JSON.stringify({ ok: false, message: 'Element not found for ref: ' + String(ref) });
    }
    try { if (typeof el.scrollIntoView === 'function') el.scrollIntoView({ block: 'center', behavior: 'instant' }); } catch (_) {}

    if (kind === 'click') {
      try { if (typeof el.focus === 'function') el.focus(); } catch (_) {}
      el.click();
      return JSON.stringify({ ok: true, message: 'Clicked ' + ref });
    }

    if (kind === 'type') {
      const val = text == null ? '' : String(text);
      try { if (typeof el.focus === 'function') el.focus(); } catch (_) {}
      if (el.isContentEditable) {
        el.textContent = val;
      } else {
        setNativeValue(el, val);
      }
      try { el.dispatchEvent(new Event('input', { bubbles: true })); } catch (_) {}
      try { el.dispatchEvent(new Event('change', { bubbles: true })); } catch (_) {}
      if (submit) {
        try {
          el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
          el.dispatchEvent(new KeyboardEvent('keypress', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
          el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
        } catch (_) {}
        if (el.form) {
          if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
          else if (typeof el.form.submit === 'function') el.form.submit();
        }
      }
      return JSON.stringify({ ok: true, message: 'Typed into ' + ref + (submit ? ' and submitted' : '') });
    }

    if (kind === 'select') {
      const target = (text || '').toLowerCase();
      if (el.options && el.options.length > 0) {
        let matched = false;
        for (let i = 0; i < el.options.length; i++) {
          const opt = el.options[i];
          const optVal = (opt.value || '').toLowerCase();
          const optTxt = (opt.textContent || '').trim().toLowerCase();
          if (optVal === target || optTxt === target || optTxt.includes(target)) {
            el.selectedIndex = i;
            el.value = opt.value;
            matched = true;
            break;
          }
        }
        if (!matched) {
          return JSON.stringify({ ok: false, message: 'Option not found: ' + String(text) });
        }
        try { el.dispatchEvent(new Event('input', { bubbles: true })); } catch (_) {}
        try { el.dispatchEvent(new Event('change', { bubbles: true })); } catch (_) {}
        return JSON.stringify({ ok: true, message: 'Selected "' + String(text) + '" on ' + ref });
      }
      return JSON.stringify({ ok: false, message: 'Element ' + ref + ' is not a select' });
    }

    return JSON.stringify({ ok: false, message: 'Unsupported action: ' + kind });
  } catch (err) {
    return JSON.stringify({ ok: false, message: String(err && err.message ? err.message : err) });
  }
})();
"""
    }

    /// Exports origin, localStorage, and sessionStorage as JSON string.
    public static let exportStorageScript: String = #"""
(() => {
  const dump = (store) => {
    const out = {};
    try {
      for (let i = 0; i < store.length; i++) {
        const k = store.key(i);
        if (k !== null) out[k] = store.getItem(k) || '';
      }
    } catch (_) {}
    return out;
  };
  let origin = '';
  try { origin = window.location ? window.location.origin : ''; } catch (_) {}
  return JSON.stringify({
    origin,
    localStorage: dump(window.localStorage),
    sessionStorage: dump(window.sessionStorage)
  });
})();
"""#

    /// Restores localStorage and sessionStorage for the current origin.
    public static func importStorageScript(local: [String: String], session: [String: String]) -> String {
        let encoder = JSONEncoder()
        let localJSON = (try? encoder.encode(local)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let sessionJSON = (try? encoder.encode(session)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return """
(() => {
  const localData = \(localJSON);
  const sessionData = \(sessionJSON);
  try {
    for (const [k, v] of Object.entries(localData)) {
      window.localStorage.setItem(k, v);
    }
  } catch (_) {}
  try {
    for (const [k, v] of Object.entries(sessionData)) {
      window.sessionStorage.setItem(k, v);
    }
  } catch (_) {}
  return true;
})();
"""
    }

    /// Document-start script for Tier 2 (WKWebView) to tame background CPU/RAM usage.
    public static let runtimeTamerScript: String = #"""
(() => {
  try {
    const origRAF = window.requestAnimationFrame;
    if (typeof origRAF === 'function') {
      window.requestAnimationFrame = function(cb) {
        if (document.hidden) {
          return window.setTimeout(() => cb(performance.now()), 250);
        }
        return origRAF.call(window, cb);
      };
    }

    const origSetInterval = window.setInterval;
    if (typeof origSetInterval === 'function') {
      window.setInterval = function(fn, delay, ...args) {
        const safeDelay = document.hidden ? Math.max(Number(delay) || 0, 1000) : delay;
        return origSetInterval.call(window, fn, safeDelay, ...args);
      };
    }

    const markLazy = (root) => {
      if (!root || typeof root.querySelectorAll !== 'function') return;
      const imgs = root.querySelectorAll('img:not([loading])');
      for (let i = 0; i < imgs.length; i++) {
        imgs[i].setAttribute('loading', 'lazy');
        imgs[i].setAttribute('decoding', 'async');
      }
    };

    if (typeof MutationObserver === 'function') {
      const obs = new MutationObserver((mutations) => {
        for (const m of mutations) {
          for (const n of m.addedNodes) {
            if (n.nodeType === 1) {
              if (n.tagName === 'IMG' && !n.hasAttribute('loading')) {
                n.setAttribute('loading', 'lazy');
                n.setAttribute('decoding', 'async');
              } else {
                markLazy(n);
              }
            }
          }
        }
      });
      document.addEventListener('DOMContentLoaded', () => {
        if (document.body) {
          markLazy(document.body);
          obs.observe(document.body, { childList: true, subtree: true });
        }
      }, { once: true });
    }
  } catch (_) {}
})();
"""#

    private static func jsString(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value),
           let s = String(data: data, encoding: .utf8)
        {
            return s
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}
