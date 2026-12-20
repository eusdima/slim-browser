use ignore::WalkBuilder;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Maximum file size eligible for trigram & symbol indexing (2 MiB).
pub const MAX_INDEXABLE_FILE_SIZE: u64 = 2 * 1024 * 1024;

/// Compact representation of an indexed workspace file.
#[derive(Debug, Clone)]
pub struct FileEntry {
    pub rel_path: String,
    pub abs_path: PathBuf,
    pub size: u64,
}

const SKIP_DIRS: &[&str] = &[".git", "target", "node_modules", ".build"];

/// Fast parallel `.gitignore`-aware workspace scanner.
pub fn scan_workspace(root: &Path) -> Result<Vec<FileEntry>, String> {
    if !root.is_dir() {
        return Err(format!(
            "workspace path is not a directory: {}",
            root.display()
        ));
    }

    let collected: Mutex<Vec<FileEntry>> = Mutex::new(Vec::new());
    let walker = WalkBuilder::new(root)
        .threads(4)
        .hidden(false)
        .git_ignore(true)
        .git_global(true)
        .git_exclude(true)
        .filter_entry(|entry| {
            if entry.depth() == 0 {
                return true;
            }
            if entry.file_type().is_some_and(|ft| ft.is_dir()) {
                if let Some(name) = entry.file_name().to_str() {
                    return !SKIP_DIRS.contains(&name);
                }
            }
            true
        })
        .build_parallel();

    struct ThreadBatch<'a> {
        local: Vec<FileEntry>,
        shared: &'a Mutex<Vec<FileEntry>>,
    }

    impl Drop for ThreadBatch<'_> {
        fn drop(&mut self) {
            if !self.local.is_empty() {
                if let Ok(mut guard) = self.shared.lock() {
                    guard.append(&mut self.local);
                }
            }
        }
    }

    walker.run(|| {
        let mut batch = ThreadBatch {
            local: Vec::with_capacity(256),
            shared: &collected,
        };
        Box::new(move |res| {
            let Ok(entry) = res else {
                return ignore::WalkState::Continue;
            };
            if !entry.file_type().is_some_and(|ft| ft.is_file()) {
                return ignore::WalkState::Continue;
            }
            let abs_path = entry.into_path();
            let Ok(rel) = abs_path.strip_prefix(root) else {
                return ignore::WalkState::Continue;
            };
            let rel_path = rel.to_string_lossy().into_owned();
            let size = std::fs::metadata(&abs_path).map(|m| m.len()).unwrap_or(0);
            batch.local.push(FileEntry {
                rel_path,
                abs_path,
                size,
            });
            ignore::WalkState::Continue
        })
    });

    let mut files = collected
        .into_inner()
        .map_err(|_| "scanner mutex poisoned".to_string())?;
    files.sort_unstable_by(|a, b| a.rel_path.cmp(&b.rel_path));
    Ok(files)
}

/// Fast NUL-byte heuristic for binary file detection on the first 8 KiB.
#[inline]
pub fn is_likely_binary(buf: &[u8]) -> bool {
    let check_len = buf.len().min(8192);
    memchr::memchr(0, &buf[..check_len]).is_some()
}

/// Lightweight glob matcher supporting `*` and `?`.
/// If `pattern` contains no `/`, it matches against either the full path or the basename.
pub fn glob_matches(pattern: &str, path: &str) -> bool {
    if pattern.is_empty() || pattern == "*" {
        return true;
    }
    if !pattern.contains('/') {
        let basename = path.rsplit('/').next().unwrap_or(path);
        if glob_match_bytes(pattern.as_bytes(), basename.as_bytes()) {
            return true;
        }
    }
    glob_match_bytes(pattern.as_bytes(), path.as_bytes())
}

fn glob_match_bytes(pat: &[u8], text: &[u8]) -> bool {
    let (mut pi, mut ti) = (0usize, 0usize);
    let mut star_pi: Option<usize> = None;
    let mut star_ti: usize = 0;

    while ti < text.len() {
        if pi < pat.len() && (pat[pi] == b'?' || pat[pi] == text[ti]) {
            pi += 1;
            ti += 1;
        } else if pi < pat.len() && pat[pi] == b'*' {
            star_pi = Some(pi);
            pi += 1;
            star_ti = ti;
        } else if let Some(sp) = star_pi {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while pi < pat.len() && pat[pi] == b'*' {
        pi += 1;
    }
    pi == pat.len()
}
