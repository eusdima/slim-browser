use slim_term_proto::{FsSymbolsParams, SymbolEntry};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Language {
    Swift,
    Rust,
    TsJs,
    Python,
    Go,
    CCpp,
    Unknown,
}

impl Language {
    pub fn from_path(path: &str) -> Self {
        let ext = path.rsplit('.').next().unwrap_or("");
        match ext {
            "swift" => Self::Swift,
            "rs" => Self::Rust,
            "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs" => Self::TsJs,
            "py" => Self::Python,
            "go" => Self::Go,
            "c" | "h" | "cc" | "cpp" | "cxx" | "hpp" | "hh" | "m" | "mm" => Self::CCpp,
            _ => Self::Unknown,
        }
    }
}

/// Extract zero-allocation line-based symbols into `out`.
pub fn extract_symbols_from_line(
    lang: Language,
    rel_path: &str,
    line_no: usize,
    raw_line: &str,
    out: &mut Vec<SymbolEntry>,
) {
    let trimmed = raw_line.trim_start();
    if trimmed.is_empty()
        || trimmed.starts_with("//")
        || trimmed.starts_with('#')
        || trimmed.starts_with("/*")
        || trimmed.starts_with('*')
    {
        return;
    }

    let extracted = match lang {
        Language::Swift => parse_swift(trimmed),
        Language::Rust => parse_rust(trimmed),
        Language::TsJs => parse_ts_js(trimmed),
        Language::Python => parse_python(trimmed),
        Language::Go => parse_go(trimmed),
        Language::CCpp => parse_c_cpp(raw_line, trimmed),
        Language::Unknown => None,
    };

    if let Some((kind, name)) = extracted {
        if !name.is_empty() {
            out.push(SymbolEntry {
                path: rel_path.to_string(),
                line: line_no,
                kind: kind.to_string(),
                name: name.to_string(),
            });
        }
    }
}

/// Filter indexed symbols by `query` (substring, case-insensitive), `file` (substring),
/// `kind` (case-insensitive exact match), and `limit`.
pub fn filter_symbols(symbols: &[SymbolEntry], params: &FsSymbolsParams) -> Vec<SymbolEntry> {
    if params.limit == 0 {
        return Vec::new();
    }

    let query_lower = params
        .query
        .as_deref()
        .filter(|q| !q.is_empty())
        .map(|q| q.to_ascii_lowercase());
    let file_filter = params.file.as_deref().filter(|f| !f.is_empty());
    let kind_filter = params.kind.as_deref().filter(|k| !k.is_empty());

    let mut out = Vec::with_capacity(params.limit.min(symbols.len()));
    for sym in symbols {
        if let Some(k) = kind_filter {
            if !sym.kind.eq_ignore_ascii_case(k) {
                continue;
            }
        }
        if let Some(f) = file_filter {
            if !sym.path.contains(f) {
                continue;
            }
        }
        if let Some(ref q) = query_lower {
            if !sym.name.to_ascii_lowercase().contains(q) {
                continue;
            }
        }
        out.push(sym.clone());
        if out.len() >= params.limit {
            break;
        }
    }
    out
}

#[inline]
fn is_ident_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_' || b == b'$'
}

fn take_ident(s: &str) -> Option<&str> {
    let s = s.trim_start();
    let end = s
        .bytes()
        .position(|b| !is_ident_byte(b))
        .unwrap_or(s.len());
    if end == 0 {
        None
    } else {
        Some(&s[..end])
    }
}

fn strip_word<'a>(s: &'a str, word: &str) -> Option<&'a str> {
    let rest = s.strip_prefix(word)?;
    match rest.as_bytes().first() {
        Some(&b) if b.is_ascii_whitespace() => Some(rest.trim_start()),
        _ => None,
    }
}

fn parse_swift(mut s: &str) -> Option<(&'static str, &str)> {
    // Strip leading @attributes and Swift modifiers.
    loop {
        if s.starts_with('@') {
            // Skip @Attr or @Attr(...)
            let bytes = s.as_bytes();
            let mut i = 1;
            while i < bytes.len() && is_ident_byte(bytes[i]) {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == b'(' {
                let mut depth = 1usize;
                i += 1;
                while i < bytes.len() && depth > 0 {
                    match bytes[i] {
                        b'(' => depth += 1,
                        b')' => depth -= 1,
                        _ => {}
                    }
                    i += 1;
                }
            }
            s = s[i..].trim_start();
            continue;
        }
        let mut matched = false;
        for kw in [
            "public",
            "private",
            "fileprivate",
            "internal",
            "open",
            "final",
            "static",
            "override",
            "mutating",
            "nonmutating",
            "nonisolated",
            "indirect",
            "convenience",
            "required",
            "lazy",
            "weak",
            "unowned",
            "async",
            "distributed",
        ] {
            if let Some(rest) = strip_word(s, kw) {
                s = rest;
                matched = true;
                break;
            }
        }
        if !matched {
            // Handle `class func ...`
            if let Some(rest) = strip_word(s, "class") {
                if strip_word(rest, "func").is_some() {
                    s = rest;
                    continue;
                }
            }
            break;
        }
    }

    for kind in ["func", "class", "struct", "actor", "enum", "protocol"] {
        if let Some(rest) = strip_word(s, kind) {
            return take_ident(rest).map(|name| (kind, name));
        }
    }
    None
}

fn parse_rust(mut s: &str) -> Option<(&'static str, &str)> {
    // Strip `pub`, `pub(...)`, `async`, `unsafe`, `const`, `default`, `extern "..."`
    loop {
        if let Some(rest) = s.strip_prefix("pub") {
            if rest.starts_with('(') {
                if let Some(close) = rest.find(')') {
                    s = rest[close + 1..].trim_start();
                    continue;
                }
            } else if rest.as_bytes().first().is_some_and(u8::is_ascii_whitespace) {
                s = rest.trim_start();
                continue;
            }
        }
        if let Some(rest) = strip_word(s, "extern") {
            if let Some(after_q) = rest.strip_prefix('"') {
                if let Some(end_q) = after_q.find('"') {
                    s = after_q[end_q + 1..].trim_start();
                    continue;
                }
            }
            s = rest;
            continue;
        }
        let mut matched = false;
        for kw in ["async", "unsafe", "const", "default"] {
            if let Some(rest) = strip_word(s, kw) {
                s = rest;
                matched = true;
                break;
            }
        }
        if !matched {
            break;
        }
    }

    for kind in ["fn", "struct", "enum", "trait", "mod"] {
        if let Some(rest) = strip_word(s, kind) {
            return take_ident(rest).map(|name| (kind, name));
        }
    }

    if let Some(mut rest) = strip_word(s, "impl") {
        // Skip optional generic params `impl<T> ...`
        if rest.starts_with('<') {
            let mut depth = 0usize;
            for (i, b) in rest.bytes().enumerate() {
                match b {
                    b'<' => depth += 1,
                    b'>' => {
                        depth = depth.saturating_sub(1);
                        if depth == 0 {
                            rest = rest[i + 1..].trim_start();
                            break;
                        }
                    }
                    _ => {}
                }
            }
        }
        // Take the target type name (if `Trait for Type`, take `Type`; otherwise first ident)
        let head = rest.split('{').next().unwrap_or(rest).trim();
        let target = if let Some((_, rhs)) = head.split_once(" for ") {
            rhs.trim()
        } else {
            head
        };
        return take_ident(target).map(|name| ("impl", name));
    }

    None
}

fn parse_ts_js(mut s: &str) -> Option<(&'static str, &str)> {
    let mut is_export = false;
    loop {
        if let Some(rest) = strip_word(s, "export") {
            is_export = true;
            s = rest;
            continue;
        }
        let mut matched = false;
        for kw in ["default", "async", "abstract", "declare"] {
            if let Some(rest) = strip_word(s, kw) {
                s = rest;
                matched = true;
                break;
            }
        }
        if !matched {
            break;
        }
    }

    for kind in ["function", "class", "interface", "type"] {
        if let Some(rest) = strip_word(s, kind) {
            // Handle `function* gen()`
            let rest = rest.strip_prefix('*').map(str::trim_start).unwrap_or(rest);
            return take_ident(rest).map(|name| (kind, name));
        }
    }

    if is_export {
        if let Some(rest) = strip_word(s, "const") {
            return take_ident(rest).map(|name| ("const", name));
        }
    }
    None
}

fn parse_python(mut s: &str) -> Option<(&'static str, &str)> {
    if let Some(rest) = strip_word(s, "async") {
        s = rest;
    }
    if let Some(rest) = strip_word(s, "def") {
        return take_ident(rest).map(|name| ("def", name));
    }
    if let Some(rest) = strip_word(s, "class") {
        return take_ident(rest).map(|name| ("class", name));
    }
    None
}

fn parse_go(s: &str) -> Option<(&'static str, &str)> {
    if let Some(rest) = strip_word(s, "func") {
        // Handle method receiver: `func (r *Recv) Name(...)`
        let after_recv = if rest.starts_with('(') {
            let close = rest.find(')')?;
            rest[close + 1..].trim_start()
        } else {
            rest
        };
        return take_ident(after_recv).map(|name| ("func", name));
    }
    if let Some(rest) = strip_word(s, "type") {
        return take_ident(rest).map(|name| ("type", name));
    }
    None
}

fn parse_c_cpp<'a>(raw_line: &'a str, trimmed: &'a str) -> Option<(&'static str, &'a str)> {
    // Only consider top-level or lightly-indented declarations for C/C++
    for kind in ["struct", "class", "enum", "namespace"] {
        if let Some(rest) = strip_word(trimmed, kind) {
            let rest = strip_word(rest, "class").unwrap_or(rest); // `enum class Foo`
            if let Some(name) = take_ident(rest) {
                // Avoid forward declarations ending with `;` unless it's a definition or typedef
                if !trimmed.ends_with(';') || trimmed.contains('{') {
                    return Some((kind, name));
                }
            }
        }
    }

    // Top-level C/C++ function definition heuristic (column 0, contains '(' and not control flow)
    if !raw_line.starts_with(' ') && !raw_line.starts_with('\t') {
        if let Some(paren_idx) = trimmed.find('(') {
            if !trimmed.ends_with(';') && (trimmed.contains(')') || trimmed.ends_with('(')) {
                let before = trimmed[..paren_idx].trim_end();
                // Extract trailing identifier (handling `Foo::bar` or `*foo`)
                let name_start = before
                    .bytes()
                    .rposition(|b| !is_ident_byte(b))
                    .map(|p| p + 1)
                    .unwrap_or(0);
                let name = &before[name_start..];
                if !name.is_empty()
                    && !matches!(
                        name,
                        "if" | "for" | "while" | "switch" | "return" | "else" | "catch" | "sizeof"
                    )
                    && name_start > 0
                {
                    return Some(("fn", name));
                }
            }
        }
    }

    None
}
