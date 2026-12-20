use flate2::read::ZlibDecoder;
use ignore::WalkBuilder;
use rustc_hash::FxHashSet;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Read;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::Instant;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HeadInfo {
    pub branch: String,
    pub sha: String,
    pub short_sha: String,
    pub detached: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexEntry {
    pub path: String,
    pub mtime_sec: u32,
    pub mtime_nsec: u32,
    pub file_size: u32,
    pub mode: u32,
    pub sha1: [u8; 20],
    pub flags: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct StatusReport {
    pub branch: String,
    pub short_sha: String,
    pub clean: bool,
    pub modified: Vec<String>,
    pub deleted: Vec<String>,
    pub untracked: Vec<String>,
    pub duration_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CommitInfo {
    pub sha: String,
    pub short_sha: String,
    pub author: String,
    pub date: String,
    pub subject: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiffEntry {
    pub old_mode: String,
    pub new_mode: String,
    pub old_sha: String,
    pub new_sha: String,
    pub status: String,
    pub path: String,
    pub dst_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VerifyDiffReport {
    pub ok: bool,
    pub base: String,
    pub candidate: String,
    pub entries: Vec<DiffEntry>,
    pub forbidden_renames_detected: Vec<String>,
}

/// Resolves the real git binary once, bypassing macOS's slow `/usr/bin/git` `xcrun` shim (~30 ms saved per call).
pub fn real_git_path() -> &'static PathBuf {
    static GIT_PATH: OnceLock<PathBuf> = OnceLock::new();
    GIT_PATH.get_or_init(|| {
        let candidates = [
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/usr/bin/git",
        ];
        for c in candidates {
            let p = Path::new(c);
            if p.is_file() {
                return p.to_path_buf();
            }
        }
        PathBuf::from("git")
    })
}

/// Runs `real_git` in `root` with the given arguments and returns stdout.
pub fn run_git(root: &Path, args: &[&str]) -> Result<String, String> {
    run_git_env(root, args, &[])
}

/// Runs `real_git` in `root` with extra environment variables and returns stdout.
pub fn run_git_env(root: &Path, args: &[&str], envs: &[(&str, &str)]) -> Result<String, String> {
    let mut cmd = Command::new(real_git_path());
    cmd.current_dir(root).args(args);
    for (k, v) in envs {
        cmd.env(k, v);
    }
    let output = cmd
        .output()
        .map_err(|e| format!("failed to execute git {:?}: {e}", args))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        return Err(format!("git {} failed: {}", args.join(" "), detail));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// Walks up from `start` until it finds a directory containing `.git` (dir or worktree file).
pub fn find_git_root(start: &Path) -> Result<PathBuf, String> {
    let abs = if start.is_absolute() {
        start.to_path_buf()
    } else {
        std::env::current_dir()
            .map_err(|e| format!("cannot get cwd: {e}"))?
            .join(start)
    };
    let mut cur = if abs.is_file() {
        abs.parent().unwrap_or(&abs).to_path_buf()
    } else {
        abs
    };
    loop {
        let dot_git = cur.join(".git");
        if dot_git.is_dir() || dot_git.is_file() {
            return Ok(cur);
        }
        if !cur.pop() {
            return Err(format!("not a git repository: {}", start.display()));
        }
    }
}

/// Resolves the actual `.git` directory (handling worktree/submodule `.git` pointer files).
pub fn resolve_git_dir(root: &Path) -> Result<PathBuf, String> {
    let dot_git = root.join(".git");
    if dot_git.is_dir() {
        return Ok(dot_git);
    }
    if dot_git.is_file() {
        let content = fs::read_to_string(&dot_git)
            .map_err(|e| format!("failed to read {}: {e}", dot_git.display()))?;
        if let Some(rest) = content.trim().strip_prefix("gitdir:") {
            let rel = rest.trim();
            let p = Path::new(rel);
            return Ok(if p.is_absolute() {
                p.to_path_buf()
            } else {
                root.join(p)
            });
        }
        return Err(format!("invalid .git file: {}", dot_git.display()));
    }
    Err(format!("no .git found in {}", root.display()))
}

/// Resolves the common git directory (for worktrees with a `commondir` file).
pub fn resolve_common_dir(git_dir: &Path) -> PathBuf {
    let commondir_file = git_dir.join("commondir");
    if let Ok(content) = fs::read_to_string(&commondir_file) {
        let trimmed = content.trim();
        if !trimmed.is_empty() {
            let p = Path::new(trimmed);
            return if p.is_absolute() {
                p.to_path_buf()
            } else {
                git_dir.join(p)
            };
        }
    }
    git_dir.to_path_buf()
}

/// Resolves a ref name (e.g. `refs/heads/main`) from loose refs or `packed-refs`.
pub fn resolve_ref(git_dir: &Path, ref_name: &str) -> Result<Option<String>, String> {
    resolve_ref_inner(git_dir, ref_name, 0)
}

fn resolve_ref_inner(git_dir: &Path, ref_name: &str, depth: usize) -> Result<Option<String>, String> {
    if depth > 10 {
        return Err(format!("symbolic ref loop detected for {ref_name}"));
    }
    let common_dir = resolve_common_dir(git_dir);

    // 1. Check loose ref in git_dir and common_dir
    for base in [git_dir, common_dir.as_path()] {
        let loose = base.join(ref_name);
        if let Ok(content) = fs::read_to_string(&loose) {
            let trimmed = content.trim();
            if let Some(target) = trimmed.strip_prefix("ref:") {
                return resolve_ref_inner(git_dir, target.trim(), depth + 1);
            }
            if !trimmed.is_empty() {
                return Ok(Some(trimmed.to_string()));
            }
        }
    }

    // 2. Check packed-refs
    let packed = common_dir.join("packed-refs");
    if let Ok(content) = fs::read_to_string(&packed) {
        for line in content.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with('^') {
                continue;
            }
            if let Some((sha, name)) = line.split_once(' ')
                && name == ref_name
            {
                return Ok(Some(sha.to_string()));
            }
        }
    }

    Ok(None)
}

/// Reads `.git/HEAD` and resolves the branch and SHA in ~20-50 µs without spawning `git`.
pub fn read_head(root: &Path) -> Result<HeadInfo, String> {
    let git_dir = resolve_git_dir(root)?;
    let head_path = git_dir.join("HEAD");
    let content = fs::read_to_string(&head_path)
        .map_err(|e| format!("failed to read {}: {e}", head_path.display()))?;
    let trimmed = content.trim();

    if let Some(ref_part) = trimmed.strip_prefix("ref:") {
        let ref_name = ref_part.trim();
        let branch = ref_name
            .strip_prefix("refs/heads/")
            .unwrap_or(ref_name)
            .to_string();
        let sha = resolve_ref(&git_dir, ref_name)?.unwrap_or_default();
        let short_sha = if sha.len() >= 7 {
            sha[..7].to_string()
        } else {
            sha.clone()
        };
        Ok(HeadInfo {
            branch,
            sha,
            short_sha,
            detached: false,
        })
    } else {
        let sha = trimmed.to_string();
        let short_sha = if sha.len() >= 7 {
            sha[..7].to_string()
        } else {
            sha.clone()
        };
        Ok(HeadInfo {
            branch: "HEAD".to_string(),
            sha,
            short_sha,
            detached: true,
        })
    }
}

#[inline]
fn read_be_u16(buf: &[u8], off: usize) -> Result<u16, String> {
    let slice = buf
        .get(off..off + 2)
        .ok_or_else(|| "unexpected EOF reading u16 in git index".to_string())?;
    Ok(u16::from_be_bytes([slice[0], slice[1]]))
}

#[inline]
fn read_be_u32(buf: &[u8], off: usize) -> Result<u32, String> {
    let slice = buf
        .get(off..off + 4)
        .ok_or_else(|| "unexpected EOF reading u32 in git index".to_string())?;
    Ok(u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

/// Parses `.git/index` v2, v3, and v4 directly in pure Rust.
pub fn parse_index(root: &Path) -> Result<Vec<IndexEntry>, String> {
    let git_dir = resolve_git_dir(root)?;
    let index_path = git_dir.join("index");
    let data = match fs::read(&index_path) {
        Ok(d) => d,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(format!("failed to read {}: {e}", index_path.display())),
    };

    if data.len() < 12 {
        return Err("git index too small".to_string());
    }
    if &data[0..4] != b"DIRC" {
        return Err("invalid git index magic (expected DIRC)".to_string());
    }
    let version = read_be_u32(&data, 4)?;
    if !(2..=4).contains(&version) {
        return Err(format!("unsupported git index version: {version}"));
    }
    let count = read_be_u32(&data, 8)? as usize;

    let mut entries = Vec::with_capacity(count);
    let mut pos: usize = 12;
    let mut prev_path = String::new();

    for _ in 0..count {
        let entry_start = pos;
        if pos + 62 > data.len() {
            return Err("unexpected EOF in git index entry header".to_string());
        }
        // ctime_sec (0..4), ctime_nsec (4..8)
        let mtime_sec = read_be_u32(&data, pos + 8)?;
        let mtime_nsec = read_be_u32(&data, pos + 12)?;
        // dev (16..20), ino (20..24)
        let mode = read_be_u32(&data, pos + 24)?;
        // uid (28..32), gid (32..36)
        let file_size = read_be_u32(&data, pos + 36)?;
        let mut sha1 = [0u8; 20];
        sha1.copy_from_slice(&data[pos + 40..pos + 60]);
        let flags = read_be_u16(&data, pos + 60)?;
        pos += 62;

        // Extended flags in v3+ when bit 14 (0x4000) is set
        if version >= 3 && (flags & 0x4000) != 0 {
            if pos + 2 > data.len() {
                return Err("unexpected EOF in git index extended flags".to_string());
            }
            pos += 2;
        }

        let path = if version == 4 {
            // Decode Git's offset varint (number of bytes to strip from end of previous path)
            let mut b = *data
                .get(pos)
                .ok_or_else(|| "unexpected EOF in v4 varint".to_string())?;
            pos += 1;
            let mut strip_len = (b & 0x7f) as usize;
            while (b & 0x80) != 0 {
                b = *data
                    .get(pos)
                    .ok_or_else(|| "unexpected EOF in v4 varint continuation".to_string())?;
                pos += 1;
                strip_len = ((strip_len + 1) << 7) | ((b & 0x7f) as usize);
            }
            let nul_rel = data[pos..]
                .iter()
                .position(|&c| c == 0)
                .ok_or_else(|| "unterminated v4 index path".to_string())?;
            let suffix = std::str::from_utf8(&data[pos..pos + nul_rel])
                .map_err(|e| format!("invalid utf-8 in index path: {e}"))?;
            pos += nul_rel + 1;

            if strip_len > prev_path.len() {
                return Err(format!(
                    "corrupt v4 index: strip_len {strip_len} > prev_path len {}",
                    prev_path.len()
                ));
            }
            let prefix_len = prev_path.len() - strip_len;
            let mut full = String::with_capacity(prefix_len + suffix.len());
            full.push_str(&prev_path[..prefix_len]);
            full.push_str(suffix);
            prev_path = full.clone();
            full
        } else {
            // v2 / v3: NUL-terminated path, padded with 1-8 NULs to a multiple of 8 bytes from entry_start
            let nul_rel = data[pos..]
                .iter()
                .position(|&c| c == 0)
                .ok_or_else(|| "unterminated v2/v3 index path".to_string())?;
            let p = std::str::from_utf8(&data[pos..pos + nul_rel])
                .map_err(|e| format!("invalid utf-8 in index path: {e}"))?
                .to_string();
            let raw_len = (pos - entry_start) + nul_rel;
            // Must include at least 1 NUL and round up to a multiple of 8
            let padded_len = (raw_len + 8) & !7;
            pos = entry_start + padded_len;
            p
        };

        entries.push(IndexEntry {
            path,
            mtime_sec,
            mtime_nsec,
            file_size,
            mode,
            sha1,
            flags,
        });
    }

    Ok(entries)
}

/// Computes git status in ~100-400 µs using native index parsing, `libc::lstat`, and `.gitignore`-aware walk.
pub fn fast_status(root: &Path) -> Result<StatusReport, String> {
    let t0 = Instant::now();
    let head = read_head(root)?;
    let entries = parse_index(root)?;

    let mut tracked: FxHashSet<String> = FxHashSet::with_capacity_and_hasher(entries.len(), Default::default());
    let mut modified = Vec::new();
    let mut deleted = Vec::new();

    // Reusable C-string path buffer to avoid per-file heap allocations
    let root_bytes = root.as_os_str().as_bytes();
    let mut path_buf: Vec<u8> = Vec::with_capacity(root_bytes.len() + 256);
    path_buf.extend_from_slice(root_bytes);
    if !root_bytes.ends_with(b"/") {
        path_buf.push(b'/');
    }
    let base_len = path_buf.len();

    for entry in &entries {
        // Track all index paths (including merge conflict stages)
        let newly_inserted = tracked.insert(entry.path.clone());
        if !newly_inserted {
            continue;
        }

        path_buf.truncate(base_len);
        path_buf.extend_from_slice(entry.path.as_bytes());
        path_buf.push(0);

        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        let rc = unsafe { libc::lstat(path_buf.as_ptr() as *const libc::c_char, &mut st) };
        if rc != 0 {
            deleted.push(entry.path.clone());
            continue;
        }

        // Skip gitlink/submodule entries for file size/mtime comparison
        if (entry.mode & 0o170000) == 0o160000 {
            continue;
        }

        let size_diff = (st.st_size as u32) != entry.file_size;
        let mtime_sec_diff = (st.st_mtime as u32) != entry.mtime_sec;
        let mtime_nsec_diff =
            entry.mtime_nsec != 0 && (st.st_mtime_nsec as u32) != entry.mtime_nsec;

        if size_diff || mtime_sec_diff || mtime_nsec_diff {
            modified.push(entry.path.clone());
        }
    }

    // Fast .gitignore-aware walk for untracked files (skip parent/global config overhead for <500 µs speed)
    let mut untracked = Vec::new();
    let walker = WalkBuilder::new(root)
        .hidden(false)
        .ignore(false)
        .parents(false)
        .git_ignore(true)
        .git_global(false)
        .git_exclude(true)
        .require_git(false)
        .filter_entry(|dent| {
            if dent.depth() == 0 {
                return true;
            }
            let name = dent.file_name().as_bytes();
            !matches!(name, b".git" | b"target" | b".build" | b"node_modules")
        })
        .build();

    for dent in walker.flatten() {
        if dent.depth() == 0 {
            continue;
        }
        let is_file_like = dent
            .file_type()
            .is_some_and(|ft| ft.is_file() || ft.is_symlink());
        if !is_file_like {
            continue;
        }
        if let Ok(rel) = dent.path().strip_prefix(root)
            && let Some(rel_str) = rel.to_str()
            && !tracked.contains(rel_str)
        {
            untracked.push(rel_str.to_string());
        }
    }

    modified.sort();
    deleted.sort();
    untracked.sort();

    let clean = modified.is_empty() && deleted.is_empty() && untracked.is_empty();
    let duration_us = t0.elapsed().as_micros() as u64;

    Ok(StatusReport {
        branch: head.branch,
        short_sha: head.short_sha,
        clean,
        modified,
        deleted,
        untracked,
        duration_us,
    })
}

/// Reads up to `limit` commits starting from `HEAD` via native loose-object zlib decompression,
/// seamlessly falling back to `real_git` if a commit is stored in a packfile.
pub fn read_commit_log(root: &Path, limit: usize) -> Result<Vec<CommitInfo>, String> {
    if limit == 0 {
        return Ok(Vec::new());
    }
    let head = read_head(root)?;
    if head.sha.is_empty() {
        return Ok(Vec::new());
    }

    let git_dir = resolve_git_dir(root)?;
    let common_dir = resolve_common_dir(&git_dir);
    let objects_dir = common_dir.join("objects");

    let mut commits = Vec::with_capacity(limit.min(64));
    let mut current_sha = head.sha;

    while commits.len() < limit && current_sha.len() == 40 {
        let loose_path = objects_dir
            .join(&current_sha[0..2])
            .join(&current_sha[2..]);
        let raw_file = match fs::File::open(&loose_path) {
            Ok(f) => f,
            Err(_) => {
                // Hit a packfile (or missing loose object) -> seamless fallback to real_git for remainder
                let remaining = limit - commits.len();
                let mut fallback = read_commit_log_git(root, &current_sha, remaining)?;
                commits.append(&mut fallback);
                break;
            }
        };

        let mut decoder = ZlibDecoder::new(raw_file);
        let mut buf = Vec::with_capacity(512);
        if decoder.read_to_end(&mut buf).is_err() {
            let remaining = limit - commits.len();
            let mut fallback = read_commit_log_git(root, &current_sha, remaining)?;
            commits.append(&mut fallback);
            break;
        }

        let Some(nul_pos) = buf.iter().position(|&b| b == 0) else {
            break;
        };
        let body = String::from_utf8_lossy(&buf[nul_pos + 1..]);

        let mut first_parent: Option<String> = None;
        let mut author = String::new();
        let mut date = String::new();
        let mut subject = String::new();

        let mut lines = body.lines();
        for line in lines.by_ref() {
            if line.is_empty() {
                break;
            }
            if let Some(p) = line.strip_prefix("parent ") {
                if first_parent.is_none() {
                    first_parent = Some(p.trim().to_string());
                }
            } else if let Some(a) = line.strip_prefix("author ") {
                let (parsed_author, parsed_date) = parse_author_line(a);
                author = parsed_author;
                date = parsed_date;
            }
        }
        if let Some(subj) = lines.next() {
            subject = subj.trim().to_string();
        }

        let short_sha = current_sha[..7].to_string();
        commits.push(CommitInfo {
            sha: current_sha,
            short_sha,
            author,
            date,
            subject,
        });

        match first_parent {
            Some(p) => current_sha = p,
            None => break,
        }
    }

    Ok(commits)
}

fn parse_author_line(line: &str) -> (String, String) {
    // Format: "Name <email> 1700000000 +0000"
    if let Some(gt) = line.rfind('>') {
        let name_email = line[..=gt].trim();
        let author = if let Some(lt) = name_email.find('<') {
            name_email[..lt].trim().to_string()
        } else {
            name_email.to_string()
        };
        let rest = line[gt + 1..].trim();
        let date = rest.split_whitespace().next().unwrap_or("").to_string();
        (author, date)
    } else {
        (line.trim().to_string(), String::new())
    }
}

fn read_commit_log_git(root: &Path, start_sha: &str, limit: usize) -> Result<Vec<CommitInfo>, String> {
    let limit_arg = format!("-n{limit}");
    let out = run_git(
        root,
        &["log", &limit_arg, "--format=%H%x1f%an%x1f%at%x1f%s", start_sha],
    )?;
    let mut res = Vec::new();
    for line in out.lines() {
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split('\x1f');
        let sha = parts.next().unwrap_or("").to_string();
        let author = parts.next().unwrap_or("").to_string();
        let date = parts.next().unwrap_or("").to_string();
        let subject = parts.next().unwrap_or("").to_string();
        let short_sha = if sha.len() >= 7 {
            sha[..7].to_string()
        } else {
            sha.clone()
        };
        res.push(CommitInfo {
            sha,
            short_sha,
            author,
            date,
            subject,
        });
    }
    Ok(res)
}

/// Fast diff wrapper using `real_git`.
pub fn git_diff(root: &Path, target: Option<&str>, max_chars: Option<usize>) -> Result<String, String> {
    let out = match target {
        None | Some("") => run_git(root, &["diff"])?,
        Some("staged") | Some("--cached") => run_git(root, &["diff", "--cached"])?,
        Some(t) => run_git(root, &["diff", t])?,
    };
    if let Some(limit) = max_chars
        && out.len() > limit
    {
        let truncated: String = out.chars().take(limit).collect();
        return Ok(format!(
            "{truncated}\n... [truncated at {limit} chars, total {} bytes]",
            out.len()
        ));
    }
    Ok(out)
}

/// Fail-closed verified diff between `base` and `candidate` using
/// `git diff --no-renames --raw -z <base> <candidate> --`.
/// Rejects any non-zero git exit, malformed NUL-delimited record, rename/copy status,
/// or forbidden `(old_path, new_path)` pair appearing as `D <old_path>` + `A <new_path>`.
pub fn verify_diff(
    root: &Path,
    base: &str,
    candidate: &str,
    forbidden_renames: &[(String, String)],
) -> Result<VerifyDiffReport, String> {
    let output = Command::new(real_git_path())
        .current_dir(root)
        .args([
            "diff",
            "--no-renames",
            "--raw",
            "-z",
            base,
            candidate,
            "--",
        ])
        .output()
        .map_err(|e| format!("failed to execute git diff --no-renames --raw -z: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&output.stdout).trim().to_string();
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        return Err(format!(
            "git diff --no-renames --raw -z {base} {candidate} failed (exit {:?}): {detail}",
            output.status.code()
        ));
    }

    let mut entries = Vec::new();
    let mut rest = output.stdout.as_slice();
    while !rest.is_empty() {
        let Some(header_nul) = rest.iter().position(|&b| b == 0) else {
            return Err(
                "malformed git diff --raw -z output: missing NUL terminator after header"
                    .to_string(),
            );
        };
        let header = std::str::from_utf8(&rest[..header_nul])
            .map_err(|e| format!("malformed git diff --raw -z header utf-8: {e}"))?;
        rest = &rest[header_nul + 1..];

        let Some(body) = header.strip_prefix(':') else {
            return Err(format!(
                "malformed git diff --raw -z header (missing leading ':'): {header}"
            ));
        };
        let parts: Vec<&str> = body.split_whitespace().collect();
        if parts.len() != 5 {
            return Err(format!(
                "malformed git diff --raw -z header (expected 5 fields, got {}): {header}",
                parts.len()
            ));
        }
        let old_mode = parts[0].to_string();
        let new_mode = parts[1].to_string();
        let old_sha = parts[2].to_string();
        let new_sha = parts[3].to_string();
        let status = parts[4].to_string();
        if status.is_empty() {
            return Err(format!("malformed git diff --raw -z header: empty status in {header}"));
        }

        let Some(path_nul) = rest.iter().position(|&b| b == 0) else {
            return Err(format!(
                "malformed git diff --raw -z output: missing NUL-terminated path after {header}"
            ));
        };
        let path = std::str::from_utf8(&rest[..path_nul])
            .map_err(|e| format!("malformed git diff --raw -z path utf-8: {e}"))?
            .to_string();
        rest = &rest[path_nul + 1..];
        if path.is_empty() {
            return Err("malformed git diff --raw -z output: empty path".to_string());
        }

        let dst_path = if status.starts_with('R') || status.starts_with('C') {
            let Some(dst_nul) = rest.iter().position(|&b| b == 0) else {
                return Err(format!(
                    "malformed git diff --raw -z output: missing destination path for {status} {path}"
                ));
            };
            let dst = std::str::from_utf8(&rest[..dst_nul])
                .map_err(|e| format!("malformed git diff --raw -z dst_path utf-8: {e}"))?
                .to_string();
            rest = &rest[dst_nul + 1..];
            if dst.is_empty() {
                return Err(format!(
                    "malformed git diff --raw -z output: empty destination path for {status} {path}"
                ));
            }
            Some(dst)
        } else {
            None
        };

        entries.push(DiffEntry {
            old_mode,
            new_mode,
            old_sha,
            new_sha,
            status,
            path,
            dst_path,
        });
    }

    for entry in &entries {
        if entry.status.starts_with('R') || entry.status.starts_with('C') {
            return Err(format!(
                "disallowed rename/copy status '{}' detected for '{}'",
                entry.status, entry.path
            ));
        }
    }

    let mut deleted: FxHashSet<&str> = FxHashSet::default();
    let mut added: FxHashSet<&str> = FxHashSet::default();
    for entry in &entries {
        if entry.status == "D" {
            deleted.insert(entry.path.as_str());
        } else if entry.status == "A" {
            added.insert(entry.path.as_str());
        }
    }

    let mut forbidden_renames_detected = Vec::new();
    for (old_path, new_path) in forbidden_renames {
        if deleted.contains(old_path.as_str()) && added.contains(new_path.as_str()) {
            forbidden_renames_detected.push(format!("{old_path} -> {new_path}"));
        }
    }

    if !forbidden_renames_detected.is_empty() {
        return Err(format!(
            "forbidden rename(s) detected: {}",
            forbidden_renames_detected.join(", ")
        ));
    }

    Ok(VerifyDiffReport {
        ok: true,
        base: base.to_string(),
        candidate: candidate.to_string(),
        entries,
        forbidden_renames_detected,
    })
}
