use crate::scanner::{FileEntry, MAX_INDEXABLE_FILE_SIZE, glob_matches, is_likely_binary};
use crate::symbols::{Language, extract_symbols_from_line};
use memchr::memmem;
use regex::RegexBuilder;
use rustc_hash::{FxHashMap, FxHashSet};
use slim_term_proto::{FsGrepParams, GrepHit, SymbolEntry};
use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;

/// Reusable read buffer size (32 KiB) — avoids mmap overhead on small source files.
pub const READ_BUF_SIZE: usize = 32 * 1024;

/// Lockfiles kept in the path index for `fs_find` but excluded from trigram content indexing.
const SKIP_TRIGRAM_FILENAMES: &[&str] = &[
    "Cargo.lock",
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "Package.resolved",
    "bun.lock",
];

#[inline]
pub fn is_skipped_lockfile(rel_path: &str) -> bool {
    let basename = rel_path.rsplit('/').next().unwrap_or(rel_path);
    SKIP_TRIGRAM_FILENAMES.contains(&basename)
}

/// In-memory ASCII case-folded trigram inverted index.
#[derive(Debug, Default)]
pub struct TrigramIndex {
    /// trigram key (24-bit packed lowercase ASCII) -> sorted list of `doc_id`s
    pub postings: FxHashMap<u32, Vec<u32>>,
    /// Number of files indexed into the trigram table
    pub trigram_files: usize,
}

#[inline]
fn pack_trigram(b0: u8, b1: u8, b2: u8) -> u32 {
    ((b0.to_ascii_lowercase() as u32) << 16)
        | ((b1.to_ascii_lowercase() as u32) << 8)
        | (b2.to_ascii_lowercase() as u32)
}

/// Build the trigram inverted index and extract symbols in a single pass over `files`
/// using a reusable 32 KiB `read()` buffer.
pub fn build_trigram_and_symbols(files: &[FileEntry]) -> (TrigramIndex, Vec<SymbolEntry>) {
    let mut postings: FxHashMap<u32, Vec<u32>> = FxHashMap::default();
    let mut trigram_files = 0usize;
    let mut symbols: Vec<SymbolEntry> = Vec::new();

    let mut buf = vec![0u8; READ_BUF_SIZE];
    let mut seen_trigrams: FxHashSet<u32> = FxHashSet::default();
    let mut line_carry: Vec<u8> = Vec::with_capacity(512);

    for (idx, entry) in files.iter().enumerate() {
        if entry.size == 0
            || entry.size > MAX_INDEXABLE_FILE_SIZE
            || is_skipped_lockfile(&entry.rel_path)
        {
            continue;
        }
        let Ok(mut file) = File::open(&entry.abs_path) else {
            continue;
        };

        let lang = Language::from_path(&entry.rel_path);
        seen_trigrams.clear();
        line_carry.clear();

        let mut is_first_chunk = true;
        let mut is_binary = false;
        let mut prev2: [u8; 2] = [0; 2];
        let mut prev_len: usize = 0;
        let mut line_no: usize = 1;

        loop {
            let n = match file.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(_) => {
                    is_binary = true;
                    break;
                }
            };
            let chunk = &buf[..n];

            if is_first_chunk {
                is_first_chunk = false;
                if is_likely_binary(chunk) {
                    is_binary = true;
                    break;
                }
            }

            // 1. Trigrams across chunk boundary
            if prev_len == 2 && n >= 1 {
                seen_trigrams.insert(pack_trigram(prev2[0], prev2[1], chunk[0]));
            }
            if prev_len >= 1 && n >= 2 {
                let last = if prev_len == 2 { prev2[1] } else { prev2[0] };
                seen_trigrams.insert(pack_trigram(last, chunk[0], chunk[1]));
            }
            if n >= 3 {
                for w in chunk.windows(3) {
                    seen_trigrams.insert(pack_trigram(w[0], w[1], w[2]));
                }
            }

            // Update 2-byte boundary tail
            if n >= 2 {
                prev2[0] = chunk[n - 2];
                prev2[1] = chunk[n - 1];
                prev_len = 2;
            } else if n == 1 {
                if prev_len == 0 {
                    prev2[0] = chunk[0];
                    prev_len = 1;
                } else {
                    prev2[0] = if prev_len == 2 { prev2[1] } else { prev2[0] };
                    prev2[1] = chunk[0];
                    prev_len = 2;
                }
            }

            // 2. Single-pass symbol extraction (if supported language)
            if lang != Language::Unknown {
                let mut start = 0usize;
                for nl_pos in memchr::memchr_iter(b'\n', chunk) {
                    let slice = &chunk[start..nl_pos];
                    if line_carry.is_empty() {
                        if let Ok(line_str) = std::str::from_utf8(slice) {
                            extract_symbols_from_line(
                                lang,
                                &entry.rel_path,
                                line_no,
                                line_str,
                                &mut symbols,
                            );
                        }
                    } else {
                        line_carry.extend_from_slice(slice);
                        if let Ok(line_str) = std::str::from_utf8(&line_carry) {
                            extract_symbols_from_line(
                                lang,
                                &entry.rel_path,
                                line_no,
                                line_str,
                                &mut symbols,
                            );
                        }
                        line_carry.clear();
                    }
                    line_no += 1;
                    start = nl_pos + 1;
                }
                if start < n {
                    line_carry.extend_from_slice(&chunk[start..]);
                }
            }
        }

        if is_binary {
            continue;
        }

        // Flush final unterminated line for symbols
        if lang != Language::Unknown && !line_carry.is_empty() {
            if let Ok(line_str) = std::str::from_utf8(&line_carry) {
                extract_symbols_from_line(lang, &entry.rel_path, line_no, line_str, &mut symbols);
            }
            line_carry.clear();
        }

        let doc_id = idx as u32;
        for tri in seen_trigrams.drain() {
            postings.entry(tri).or_default().push(doc_id);
        }
        trigram_files += 1;
    }

    (
        TrigramIndex {
            postings,
            trigram_files,
        },
        symbols,
    )
}

impl TrigramIndex {
    /// Intersect posting lists for all ASCII-lowercased trigrams in `pattern`,
    /// starting with the shortest posting list.
    pub fn query_candidates(&self, pattern: &str) -> Vec<u32> {
        let bytes = pattern.as_bytes();
        if bytes.len() < 3 {
            return Vec::new();
        }

        let mut lists: Vec<&[u32]> = Vec::with_capacity(bytes.len() - 2);
        let mut seen: FxHashSet<u32> = FxHashSet::default();
        for w in bytes.windows(3) {
            let tri = pack_trigram(w[0], w[1], w[2]);
            if !seen.insert(tri) {
                continue;
            }
            let Some(posting) = self.postings.get(&tri) else {
                return Vec::new();
            };
            lists.push(posting.as_slice());
        }

        if lists.is_empty() {
            return Vec::new();
        }

        lists.sort_unstable_by_key(|l| l.len());
        let mut current = lists[0].to_vec();
        let mut next_buf = Vec::with_capacity(current.len());

        for list in &lists[1..] {
            next_buf.clear();
            intersect_sorted(&current, list, &mut next_buf);
            std::mem::swap(&mut current, &mut next_buf);
            if current.is_empty() {
                break;
            }
        }

        current
    }
}

fn intersect_sorted(a: &[u32], b: &[u32], out: &mut Vec<u32>) {
    let (mut i, mut j) = (0usize, 0usize);
    while i < a.len() && j < b.len() {
        match a[i].cmp(&b[j]) {
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
            std::cmp::Ordering::Equal => {
                out.push(a[i]);
                i += 1;
                j += 1;
            }
        }
    }
}

enum Matcher {
    LiteralExact(memmem::Finder<'static>),
    LiteralLower(memmem::Finder<'static>),
    Regex(regex::Regex),
}

impl Matcher {
    fn is_match(&self, line: &[u8], scratch_lower: &mut Vec<u8>) -> bool {
        match self {
            Matcher::LiteralExact(finder) => finder.find(line).is_some(),
            Matcher::LiteralLower(finder) => {
                scratch_lower.clear();
                scratch_lower.extend(line.iter().map(|b| b.to_ascii_lowercase()));
                finder.find(scratch_lower).is_some()
            }
            Matcher::Regex(re) => {
                let s = String::from_utf8_lossy(line);
                re.is_match(&s)
            }
        }
    }
}

/// Execute grep against `files` + `trigram_index`.
/// Returns `(candidates_checked, used_trigram_index, hits)`.
pub fn grep_files(
    files: &[FileEntry],
    trigram_index: &TrigramIndex,
    params: &FsGrepParams,
) -> Result<(usize, bool, Vec<GrepHit>), String> {
    if params.pattern.is_empty() || params.limit == 0 {
        return Ok((0, false, Vec::new()));
    }

    let matcher = if params.regex {
        let re = RegexBuilder::new(&params.pattern)
            .case_insensitive(params.case_insensitive)
            .build()
            .map_err(|e| format!("invalid regex: {e}"))?;
        Matcher::Regex(re)
    } else if params.case_insensitive {
        let lower = params.pattern.to_ascii_lowercase().into_bytes();
        Matcher::LiteralLower(memmem::Finder::new(&lower).into_owned())
    } else {
        Matcher::LiteralExact(memmem::Finder::new(params.pattern.as_bytes()).into_owned())
    };

    let use_trigram = !params.regex && params.pattern.len() >= 3;
    let candidates: Vec<u32> = if use_trigram {
        trigram_index.query_candidates(&params.pattern)
    } else {
        (0..files.len() as u32).collect()
    };

    let glob_pat = params.glob.as_deref().filter(|g| !g.is_empty());
    let mut hits: Vec<GrepHit> = Vec::new();
    let mut candidates_checked = 0usize;

    let mut read_buf = vec![0u8; READ_BUF_SIZE];
    let mut content_buf: Vec<u8> = Vec::with_capacity(READ_BUF_SIZE);
    let mut scratch_lower: Vec<u8> = Vec::with_capacity(256);

    for doc_id in candidates {
        if hits.len() >= params.limit {
            break;
        }
        let Some(entry) = files.get(doc_id as usize) else {
            continue;
        };
        if entry.size == 0 || entry.size > MAX_INDEXABLE_FILE_SIZE {
            continue;
        }
        if let Some(g) = glob_pat {
            if !glob_matches(g, &entry.rel_path) {
                continue;
            }
        } else if is_skipped_lockfile(&entry.rel_path) {
            continue;
        }

        let Ok(mut file) = File::open(&entry.abs_path) else {
            continue;
        };

        candidates_checked += 1;
        content_buf.clear();

        let mut is_first = true;
        let mut is_binary = false;
        loop {
            let n = match file.read(&mut read_buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(_) => {
                    is_binary = true;
                    break;
                }
            };
            if is_first {
                is_first = false;
                if is_likely_binary(&read_buf[..n]) {
                    is_binary = true;
                    break;
                }
            }
            content_buf.extend_from_slice(&read_buf[..n]);
        }
        if is_binary || content_buf.is_empty() {
            continue;
        }

        if params.context_lines == 0 {
            let mut line_no = 1usize;
            let mut start = 0usize;
            for nl in memchr::memchr_iter(b'\n', &content_buf) {
                let raw_line = trim_cr(&content_buf[start..nl]);
                if matcher.is_match(raw_line, &mut scratch_lower) {
                    hits.push(GrepHit {
                        path: entry.rel_path.clone(),
                        line: line_no,
                        text: String::from_utf8_lossy(raw_line).into_owned(),
                    });
                    if hits.len() >= params.limit {
                        break;
                    }
                }
                line_no += 1;
                start = nl + 1;
            }
            if hits.len() < params.limit && start < content_buf.len() {
                let raw_line = trim_cr(&content_buf[start..]);
                if matcher.is_match(raw_line, &mut scratch_lower) {
                    hits.push(GrepHit {
                        path: entry.rel_path.clone(),
                        line: line_no,
                        text: String::from_utf8_lossy(raw_line).into_owned(),
                    });
                }
            }
        } else {
            let lines: Vec<&[u8]> = content_buf.split(|&b| b == b'\n').map(trim_cr).collect();
            let mut selected: BTreeMap<usize, &[u8]> = BTreeMap::new();
            let total = lines.len();
            for (i, line) in lines.iter().enumerate() {
                if matcher.is_match(line, &mut scratch_lower) {
                    let lo = i.saturating_sub(params.context_lines);
                    let hi = (i + params.context_lines).min(total - 1);
                    for j in lo..=hi {
                        selected.insert(j + 1, lines[j]);
                    }
                }
            }
            for (line_no, raw_line) in selected {
                hits.push(GrepHit {
                    path: entry.rel_path.clone(),
                    line: line_no,
                    text: String::from_utf8_lossy(raw_line).into_owned(),
                });
                if hits.len() >= params.limit {
                    break;
                }
            }
        }
    }

    Ok((candidates_checked, use_trigram, hits))
}

#[inline]
fn trim_cr(line: &[u8]) -> &[u8] {
    line.strip_suffix(b"\r").unwrap_or(line)
}
