use memchr::memchr;
use regex::Regex;
use std::fs;
use std::path::Path;
use std::sync::OnceLock;

pub const COMPACT_THRESHOLD_BYTES: usize = 12_000;
const HEAD_LINES: usize = 40;
const TAIL_LINES: usize = 40;
const MAX_ERROR_LINES: usize = 60;
const SCRATCH_DIR: &str = "/tmp/slim-term-scratch";

#[derive(Debug, Clone)]
pub struct CompactedOutput {
    pub text: String,
    pub spill_path: Option<String>,
}

/// Fast `memchr`-based ANSI escape stripper (CSI `ESC [ ...`, OSC `ESC ] ...`, and 2-byte escapes).
pub fn strip_ansi(input: &str) -> String {
    let bytes = input.as_bytes();
    let Some(first) = memchr(0x1b, bytes) else {
        return input.to_string();
    };

    let mut out = Vec::with_capacity(bytes.len());
    out.extend_from_slice(&bytes[..first]);
    let mut i = first;

    while i < bytes.len() {
        if bytes[i] == 0x1b {
            i += 1;
            if i >= bytes.len() {
                break;
            }
            match bytes[i] {
                b'[' => {
                    // CSI sequence: ESC [ <params> <intermediate> <final 0x40..=0x7E>
                    i += 1;
                    while i < bytes.len() {
                        let b = bytes[i];
                        i += 1;
                        if (0x40..=0x7e).contains(&b) {
                            break;
                        }
                    }
                }
                b']' => {
                    // OSC sequence: ESC ] ... (BEL 0x07 or ST ESC \)
                    i += 1;
                    while i < bytes.len() {
                        if bytes[i] == 0x07 {
                            i += 1;
                            break;
                        }
                        if bytes[i] == 0x1b && i + 1 < bytes.len() && bytes[i + 1] == b'\\' {
                            i += 2;
                            break;
                        }
                        i += 1;
                    }
                }
                b'(' | b')' | b'#' | b'*' | b'+' => {
                    // 3-byte charset designation sequence
                    i = (i + 2).min(bytes.len());
                }
                _ => {
                    // 2-byte escape sequence
                    i += 1;
                }
            }
        } else {
            let next = memchr(0x1b, &bytes[i..]).map_or(bytes.len(), |off| i + off);
            out.extend_from_slice(&bytes[i..next]);
            i = next;
        }
    }

    String::from_utf8_lossy(&out).into_owned()
}

/// Collapse `\r` progress-bar overwrites, keeping only the final overwritten segment per line.
pub fn collapse_cr(input: &str) -> String {
    if memchr(b'\r', input.as_bytes()).is_none() {
        return input.to_string();
    }

    let mut out = String::with_capacity(input.len());
    let mut first = true;
    for raw_line in input.split('\n') {
        if !first {
            out.push('\n');
        }
        first = false;

        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if memchr(b'\r', line.as_bytes()).is_none() {
            out.push_str(line);
        } else {
            // Keep the final non-empty overwritten segment (or empty if all segments are empty)
            let final_seg = line
                .rsplit('\r')
                .find(|seg| !seg.is_empty())
                .unwrap_or("");
            out.push_str(final_seg);
        }
    }
    out
}

/// Clean ANSI escape codes and collapse carriage-return progress bars.
pub fn clean_output(raw: &str) -> String {
    let stripped = strip_ansi(raw);
    collapse_cr(&stripped)
}

/// Detect interactive prompts at the tail of output to avoid deadlocks.
pub fn detect_prompt(text: &str) -> Option<String> {
    let cleaned = clean_output(text);
    let tail_start = cleaned.len().saturating_sub(512);
    // Walk to a valid UTF-8 char boundary
    let mut idx = tail_start;
    while idx < cleaned.len() && !cleaned.is_char_boundary(idx) {
        idx += 1;
    }
    let tail = &cleaned[idx..];

    const PATTERNS: &[&str] = &[
        "[y/n]",
        "[n/y]",
        "(y/n)",
        "(yes/no)",
        "password:",
        "passphrase:",
        "enter passphrase",
        "press any key",
        "continue?",
        "are you sure",
        "overwrite?",
    ];

    for line in tail.lines().rev().take(4) {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        for pat in PATTERNS {
            if lower.contains(pat) {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn error_line_regex() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"error|Error|ERROR|FAILED|panic|warning:").expect("valid error regex")
    })
}

/// Extractive error-first log compactor.
/// If cleaned output exceeds 12,000 bytes, writes full lossless output to
/// `/tmp/slim-term-scratch/<job_id>.log` and returns:
/// first 40 lines + up to 60 error/warning lines + last 40 lines + `spill_path`.
pub fn compact_output(raw: &str, job_id: &str, enable_compact: bool) -> CompactedOutput {
    let cleaned = clean_output(raw);
    if !enable_compact || cleaned.len() <= COMPACT_THRESHOLD_BYTES {
        return CompactedOutput {
            text: cleaned,
            spill_path: None,
        };
    }

    let spill_path = write_spill_file(job_id, raw);
    let lines: Vec<&str> = cleaned.lines().collect();
    let total_lines = lines.len();

    if total_lines <= HEAD_LINES + TAIL_LINES {
        // Long lines (e.g. minified JSON or single huge line): truncate middle by bytes.
        let mut head_end = 4000.min(cleaned.len());
        while head_end > 0 && !cleaned.is_char_boundary(head_end) {
            head_end -= 1;
        }
        let mut tail_start = cleaned.len().saturating_sub(4000);
        while tail_start < cleaned.len() && !cleaned.is_char_boundary(tail_start) {
            tail_start += 1;
        }
        let text = if head_end < tail_start {
            format!(
                "{}\n... [compacted {} bytes -> head+tail; full log: {}] ...\n{}",
                &cleaned[..head_end],
                cleaned.len(),
                spill_path.as_deref().unwrap_or("<unavailable>"),
                &cleaned[tail_start..]
            )
        } else {
            cleaned
        };
        return CompactedOutput { text, spill_path };
    }

    let head_end = HEAD_LINES.min(total_lines);
    let tail_start = total_lines.saturating_sub(TAIL_LINES).max(head_end);
    let re = error_line_regex();

    let mut error_hits: Vec<(usize, &str)> = Vec::new();
    for (idx, line) in lines[head_end..tail_start].iter().enumerate() {
        if re.is_match(line) {
            error_hits.push((head_end + idx + 1, *line));
            if error_hits.len() >= MAX_ERROR_LINES {
                break;
            }
        }
    }

    let mut out = String::with_capacity(8192);
    for line in &lines[..head_end] {
        out.push_str(line);
        out.push('\n');
    }

    let omitted = tail_start.saturating_sub(head_end);
    out.push_str(&format!(
        "\n--- [compacted {} bytes / {} lines ({} middle lines omitted); full log: {}] ---\n",
        cleaned.len(),
        total_lines,
        omitted,
        spill_path.as_deref().unwrap_or("<unavailable>")
    ));

    if !error_hits.is_empty() {
        out.push_str(&format!("--- [extracted {} error/warning lines] ---\n", error_hits.len()));
        for (lineno, line) in error_hits {
            out.push_str(&format!("L{lineno}: {line}\n"));
        }
        out.push_str("--- [tail] ---\n");
    }

    for line in &lines[tail_start..] {
        out.push_str(line);
        out.push('\n');
    }

    CompactedOutput { text: out, spill_path }
}

fn write_spill_file(job_id: &str, raw: &str) -> Option<String> {
    let dir = Path::new(SCRATCH_DIR);
    if fs::create_dir_all(dir).is_err() {
        return None;
    }
    let safe_id: String = job_id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .collect();
    let path = format!("{SCRATCH_DIR}/{safe_id}.log");
    fs::write(&path, raw).ok()?;
    Some(path)
}
