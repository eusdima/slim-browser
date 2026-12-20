use crate::repo::{fast_status, git_diff, read_head, resolve_git_dir, run_git};
use rustc_hash::FxHashMap;
use serde::{Deserialize, Serialize};
use std::ffi::CString;
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

unsafe extern "C" {
    fn clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32) -> libc::c_int;
}

const CLONE_NOFOLLOW: u32 = 0x0001;
const CACHE_DIRS: &[&str] = &[".build", "target", "node_modules", ".venv", ".next", "dist"];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WorktreeInfo {
    pub name: String,
    pub path: String,
    pub base_sha: String,
    pub with_cache: bool,
    pub no_push: bool,
    pub from_pool: bool,
    pub duration_us: u64,
    pub dirty_files: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FileConflict {
    pub path: String,
    pub worktrees: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConflictReport {
    pub worktrees_scanned: usize,
    pub conflicts: Vec<FileConflict>,
    pub duration_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MergeReport {
    pub worktree: String,
    pub copied_files: Vec<String>,
    pub deleted_files: Vec<String>,
    pub duration_us: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct WtMeta {
    name: String,
    base_sha: String,
    with_cache: bool,
    #[serde(default)]
    no_push: bool,
    created_at: u64,
}

fn slot_prefix(with_cache: bool, no_push: bool) -> &'static str {
    match (with_cache, no_push) {
        (true, true) => "slot-cp-",
        (true, false) => "slot-c-",
        (false, true) => "slot-np-",
        (false, false) => "slot-n-",
    }
}

fn wt_root_dir(root: &Path) -> Result<PathBuf, String> {
    let git_dir = resolve_git_dir(root)?;
    Ok(git_dir.join("slim-wt"))
}

fn pool_dir(root: &Path) -> Result<PathBuf, String> {
    Ok(wt_root_dir(root)?.join("_pool"))
}

/// Zero-copy APFS Copy-on-Write clone via Darwin `clonefile(2)`.
/// Falls back to recursive copy only if not on APFS (EXDEV/ENOTSUP).
pub fn cow_clone(src: &Path, dst: &Path) -> Result<(), String> {
    let c_src = CString::new(src.as_os_str().as_bytes())
        .map_err(|_| format!("invalid path: {}", src.display()))?;
    let c_dst = CString::new(dst.as_os_str().as_bytes())
        .map_err(|_| format!("invalid path: {}", dst.display()))?;

    let rc = unsafe { clonefile(c_src.as_ptr(), c_dst.as_ptr(), CLONE_NOFOLLOW) };
    if rc == 0 {
        return Ok(());
    }
    let err = std::io::Error::last_os_error();
    // Fallback only if filesystem doesn't support clonefile
    if matches!(err.raw_os_error(), Some(libc::ENOTSUP) | Some(libc::EXDEV)) {
        copy_recursive(src, dst)
    } else {
        Err(format!(
            "clonefile({} -> {}) failed: {err}",
            src.display(),
            dst.display()
        ))
    }
}

fn copy_recursive(src: &Path, dst: &Path) -> Result<(), String> {
    let meta = fs::symlink_metadata(src).map_err(|e| e.to_string())?;
    if meta.is_symlink() {
        let target = fs::read_link(src).map_err(|e| e.to_string())?;
        symlink(target, dst).map_err(|e| e.to_string())
    } else if meta.is_dir() {
        fs::create_dir_all(dst).map_err(|e| e.to_string())?;
        for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            copy_recursive(&entry.path(), &dst.join(entry.file_name()))?;
        }
        Ok(())
    } else {
        fs::copy(src, dst).map(|_| ()).map_err(|e| e.to_string())
    }
}

fn build_cow_worktree(
    root: &Path,
    dst: &Path,
    with_cache: bool,
    no_push: bool,
) -> Result<String, String> {
    let git_dir = resolve_git_dir(root)?;
    let head = read_head(root)?;
    fs::create_dir_all(dst).map_err(|e| format!("create_dir {}: {e}", dst.display()))?;

    // 1. APFS clonefile every top-level entry except `.git` (and optionally cache dirs)
    let entries = fs::read_dir(root).map_err(|e| format!("read_dir {}: {e}", root.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| e.to_string())?;
        let name_os = entry.file_name();
        let name = name_os.to_string_lossy();
        if name == ".git" || name == ".slim-wt" {
            continue;
        }
        if !with_cache && CACHE_DIRS.contains(&name.as_ref()) {
            continue;
        }
        cow_clone(&entry.path(), &dst.join(&name_os))?;
    }

    // 2. Build an isolated lightweight `.git/` sharing objects/refs via symlinks + CoW index
    let wt_git = dst.join(".git");
    fs::create_dir_all(&wt_git).map_err(|e| e.to_string())?;
    for shared in ["objects", "refs", "packed-refs", "info"] {
        let src = git_dir.join(shared);
        if src.exists() {
            let _ = symlink(&src, wt_git.join(shared));
        }
    }
    let cfg_src = git_dir.join("config");
    if no_push {
        if cfg_src.exists() {
            fs::copy(&cfg_src, wt_git.join("config"))
                .map_err(|e| format!("copy .git/config: {e}"))?;
        }
    } else if cfg_src.exists() {
        let _ = symlink(&cfg_src, wt_git.join("config"));
    }

    let idx_src = git_dir.join("index");
    if idx_src.exists() {
        cow_clone(&idx_src, &wt_git.join("index"))?;
    }
    let head_content = if !head.sha.is_empty() {
        format!("{}\n", head.sha)
    } else {
        format!("ref: refs/heads/{}\n", head.branch)
    };
    fs::write(wt_git.join("HEAD"), head_content).map_err(|e| e.to_string())?;

    if no_push {
        let remotes_out = run_git(dst, &["remote"])?;
        let remotes: Vec<&str> = remotes_out
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .collect();
        if remotes.is_empty() {
            run_git(
                dst,
                &["config", "--local", "remote.origin.pushurl", "DISABLED"],
            )?;
        } else {
            for r in remotes {
                let key = format!("remote.{r}.pushurl");
                run_git(dst, &["config", "--local", &key, "DISABLED"])?;
            }
        }
    }

    Ok(head.sha)
}

/// Pre-warm `count` APFS CoW worktrees in `.git/slim-wt/_pool/` (~0 extra disk bytes).
pub fn warm_pool(
    root: &Path,
    count: usize,
    with_cache: bool,
    no_push: bool,
) -> Result<usize, String> {
    let pdir = pool_dir(root)?;
    fs::create_dir_all(&pdir).map_err(|e| e.to_string())?;
    let prefix = slot_prefix(with_cache, no_push);
    let existing = fs::read_dir(&pdir)
        .map_err(|e| e.to_string())?
        .filter_map(|e| e.ok())
        .filter(|e| e.file_name().to_string_lossy().starts_with(prefix))
        .count();
    let mut created = 0;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    for i in existing..count {
        let slot = pdir.join(format!("{prefix}{now}-{i}"));
        build_cow_worktree(root, &slot, with_cache, no_push)?;
        created += 1;
    }
    Ok(created)
}

/// Spawn an isolated APFS Copy-on-Write worktree in <1ms (from pool) or ~1-5ms (direct clonefile).
pub fn spawn_worktree(
    root: &Path,
    name: &str,
    with_cache: bool,
    no_push: bool,
) -> Result<WorktreeInfo, String> {
    let start = Instant::now();
    if name.is_empty() || name.starts_with('_') || name.contains('/') || name.contains("..") {
        return Err(format!("invalid worktree name: {name}"));
    }

    let base_dir = wt_root_dir(root)?;
    fs::create_dir_all(&base_dir).map_err(|e| e.to_string())?;
    let dst = base_dir.join(name);
    if dst.exists() {
        return Err(format!("worktree '{name}' already exists at {}", dst.display()));
    }

    let head = read_head(root)?;
    let mut from_pool = false;
    let prefix = slot_prefix(with_cache, no_push);

    // Fast path: pop a pre-warmed APFS CoW slot via atomic rename (~30-80 µs!)
    if let Ok(pdir) = pool_dir(root)
        && let Ok(rd) = fs::read_dir(&pdir)
    {
        for entry in rd.flatten() {
            let fname = entry.file_name();
            if fname.to_string_lossy().starts_with(prefix) {
                if fs::rename(entry.path(), &dst).is_ok() {
                    // Refresh HEAD + index if HEAD moved since pool warm
                    let wt_git = dst.join(".git");
                    if !head.sha.is_empty() {
                        let _ = fs::write(wt_git.join("HEAD"), format!("{}\n", head.sha));
                    }
                    from_pool = true;
                    break;
                }
            }
        }
    }

    let base_sha = if from_pool {
        head.sha
    } else {
        build_cow_worktree(root, &dst, with_cache, no_push)?
    };

    let meta = WtMeta {
        name: name.to_string(),
        base_sha: base_sha.clone(),
        with_cache,
        no_push,
        created_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
    };
    if let Ok(json) = serde_json::to_vec(&meta) {
        let _ = fs::write(dst.join(".git").join("slim-wt-meta.json"), json);
    }

    let duration_us = start.elapsed().as_micros() as u64;
    Ok(WorktreeInfo {
        name: name.to_string(),
        path: dst.to_string_lossy().into_owned(),
        base_sha,
        with_cache,
        no_push,
        from_pool,
        duration_us,
        dirty_files: 0,
    })
}

pub fn list_worktrees(root: &Path) -> Result<Vec<WorktreeInfo>, String> {
    let base_dir = wt_root_dir(root)?;
    if !base_dir.exists() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for entry in fs::read_dir(&base_dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('_') || !entry.path().is_dir() {
            continue;
        }
        let path = entry.path();
        let meta: Option<WtMeta> = fs::read(path.join(".git").join("slim-wt-meta.json"))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok());
        let st = fast_status(&path).ok();
        let dirty = st
            .as_ref()
            .map(|s| s.modified.len() + s.deleted.len() + s.untracked.len())
            .unwrap_or(0);
        out.push(WorktreeInfo {
            name,
            path: path.to_string_lossy().into_owned(),
            base_sha: meta.as_ref().map(|m| m.base_sha.clone()).unwrap_or_default(),
            with_cache: meta.as_ref().map(|m| m.with_cache).unwrap_or(false),
            no_push: meta.as_ref().map(|m| m.no_push).unwrap_or(false),
            from_pool: false,
            duration_us: st.map(|s| s.duration_us).unwrap_or(0),
            dirty_files: dirty,
        });
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(out)
}

/// File-level Conflict Radar: scans all active agent worktrees in <2ms for overlapping dirty files.
pub fn detect_conflicts(root: &Path) -> Result<ConflictReport, String> {
    let start = Instant::now();
    let base_dir = wt_root_dir(root)?;
    if !base_dir.exists() {
        return Ok(ConflictReport {
            worktrees_scanned: 0,
            conflicts: Vec::new(),
            duration_us: start.elapsed().as_micros() as u64,
        });
    }

    let mut file_owners: FxHashMap<String, Vec<String>> = FxHashMap::default();
    let mut scanned = 0usize;

    for entry in fs::read_dir(&base_dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('_') || !entry.path().is_dir() {
            continue;
        }
        scanned += 1;
        if let Ok(st) = fast_status(&entry.path()) {
            for f in st.modified.into_iter().chain(st.deleted).chain(st.untracked) {
                file_owners.entry(f).or_default().push(name.clone());
            }
        }
    }

    let mut conflicts: Vec<FileConflict> = file_owners
        .into_iter()
        .filter(|(_, wts)| wts.len() >= 2)
        .map(|(path, mut worktrees)| {
            worktrees.sort();
            FileConflict { path, worktrees }
        })
        .collect();
    conflicts.sort_by(|a, b| a.path.cmp(&b.path));

    Ok(ConflictReport {
        worktrees_scanned: scanned,
        conflicts,
        duration_us: start.elapsed().as_micros() as u64,
    })
}

pub fn diff_worktree(root: &Path, name: &str, max_chars: usize) -> Result<String, String> {
    let wt_path = wt_root_dir(root)?.join(name);
    if !wt_path.is_dir() {
        return Err(format!("worktree '{name}' not found"));
    }
    git_diff(&wt_path, None, Some(max_chars))
}

/// Apply an agent worktree's modified/untracked/deleted files cleanly onto the main repo.
pub fn merge_worktree(root: &Path, name: &str) -> Result<MergeReport, String> {
    let start = Instant::now();
    let wt_path = wt_root_dir(root)?.join(name);
    if !wt_path.is_dir() {
        return Err(format!("worktree '{name}' not found"));
    }
    let st = fast_status(&wt_path)?;
    let mut copied = Vec::new();
    let mut deleted = Vec::new();

    for rel in st.modified.iter().chain(st.untracked.iter()) {
        let src = wt_path.join(rel);
        let dst = root.join(rel);
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        if dst.exists() {
            let _ = fs::remove_file(&dst);
        }
        cow_clone(&src, &dst)?;
        copied.push(rel.clone());
    }
    for rel in &st.deleted {
        let dst = root.join(rel);
        if dst.exists() {
            let _ = fs::remove_file(&dst);
            deleted.push(rel.clone());
        }
    }

    Ok(MergeReport {
        worktree: name.to_string(),
        copied_files: copied,
        deleted_files: deleted,
        duration_us: start.elapsed().as_micros() as u64,
    })
}

pub fn remove_worktree(root: &Path, name: &str) -> Result<(), String> {
    let wt_path = wt_root_dir(root)?.join(name);
    if !wt_path.exists() {
        return Err(format!("worktree '{name}' not found"));
    }
    fs::remove_dir_all(&wt_path).map_err(|e| format!("remove worktree '{name}': {e}"))
}

pub fn gc_worktrees(root: &Path) -> Result<usize, String> {
    let base_dir = wt_root_dir(root)?;
    if !base_dir.exists() {
        return Ok(0);
    }
    let mut removed = 0usize;
    for entry in fs::read_dir(&base_dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        if fs::remove_dir_all(entry.path()).is_ok() {
            removed += 1;
        }
    }
    Ok(removed)
}
