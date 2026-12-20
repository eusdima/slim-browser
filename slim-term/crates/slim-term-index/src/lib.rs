pub mod fuzzy;
pub mod scanner;
pub mod symbols;
pub mod trigram;

use rustc_hash::FxHashMap;
use scanner::FileEntry;
use slim_term_proto::{
    FsFindParams, FsFindResult, FsGrepParams, FsGrepResult, FsSymbolsParams, FsSymbolsResult,
    IndexWorkspaceResult, SymbolEntry,
};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Instant;
use trigram::TrigramIndex;

struct WorkspaceEntry {
    root: PathBuf,
    canonical_str: String,
    files: Vec<FileEntry>,
    trigram: TrigramIndex,
    symbols: Vec<SymbolEntry>,
    fs_gen: Arc<AtomicU64>,
    dirty: Arc<AtomicBool>,
}

/// Thread-safe manager of indexed workspaces (`Send + Sync`).
pub struct WorkspaceManager {
    workspaces: RwLock<FxHashMap<PathBuf, Arc<WorkspaceEntry>>>,
}

impl Default for WorkspaceManager {
    fn default() -> Self {
        Self::new()
    }
}

impl WorkspaceManager {
    pub fn new() -> Self {
        Self {
            workspaces: RwLock::new(FxHashMap::default()),
        }
    }

    /// Ensure `workspace` is indexed in memory. Re-indexes when `force` is true or
    /// when `bump_fs_gen` marked the workspace dirty.
    pub fn ensure_indexed(
        &self,
        workspace: &str,
        force: bool,
    ) -> Result<IndexWorkspaceResult, String> {
        let root = canonicalize_workspace(workspace)?;

        // Fast path: already indexed, not forced, and not dirty.
        let existing_handles = {
            let map = self
                .workspaces
                .read()
                .map_err(|_| "workspace lock poisoned".to_string())?;
            if let Some(entry) = map.get(&root) {
                let is_dirty = entry.dirty.load(Ordering::Acquire);
                if !force && !is_dirty {
                    return Ok(IndexWorkspaceResult {
                        workspace: entry.canonical_str.clone(),
                        file_count: entry.files.len(),
                        trigram_files: entry.trigram.trigram_files,
                        symbol_count: entry.symbols.len(),
                        fs_gen: entry.fs_gen.load(Ordering::Acquire),
                        index_time_us: 0,
                    });
                }
                Some((Arc::clone(&entry.fs_gen), Arc::clone(&entry.dirty)))
            } else {
                None
            }
        };

        // Perform indexing outside the write lock so readers aren't blocked.
        let start = Instant::now();
        let files = scanner::scan_workspace(&root)?;
        let (trigram, symbols) = trigram::build_trigram_and_symbols(&files);
        let index_time_us = start.elapsed().as_micros() as u64;

        let canonical_str = root.to_string_lossy().into_owned();
        let (fs_gen, dirty) = match existing_handles {
            Some((existing_gen, dirty)) => {
                if force && !dirty.load(Ordering::Acquire) {
                    existing_gen.fetch_add(1, Ordering::AcqRel);
                }
                dirty.store(false, Ordering::Release);
                (existing_gen, dirty)
            }
            None => (Arc::new(AtomicU64::new(1)), Arc::new(AtomicBool::new(false))),
        };

        let result = IndexWorkspaceResult {
            workspace: canonical_str.clone(),
            file_count: files.len(),
            trigram_files: trigram.trigram_files,
            symbol_count: symbols.len(),
            fs_gen: fs_gen.load(Ordering::Acquire),
            index_time_us,
        };

        let entry = Arc::new(WorkspaceEntry {
            root: root.clone(),
            canonical_str,
            files,
            trigram,
            symbols,
            fs_gen,
            dirty,
        });

        let mut map = self
            .workspaces
            .write()
            .map_err(|_| "workspace lock poisoned".to_string())?;
        map.insert(root, entry);

        Ok(result)
    }

    /// Find the most specific indexed workspace containing `path`, increment its atomic
    /// `fs_gen`, mark it dirty, and return the new generation (or `0` if none matches).
    pub fn bump_fs_gen(&self, path: &str) -> u64 {
        let target = normalize_lookup_path(path);
        let Ok(map) = self.workspaces.read() else {
            return 0;
        };
        let Some(entry) = find_containing_workspace(&map, &target) else {
            return 0;
        };
        entry.dirty.store(true, Ordering::Release);
        entry.fs_gen.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Return the current `fs_gen` for the indexed workspace containing `path` (or `0`).
    pub fn fs_gen(&self, path: &str) -> u64 {
        let target = normalize_lookup_path(path);
        let Ok(map) = self.workspaces.read() else {
            return 0;
        };
        find_containing_workspace(&map, &target)
            .map(|e| e.fs_gen.load(Ordering::Acquire))
            .unwrap_or(0)
    }

    /// Fuzzy-find files in `params.workspace` using `frizbee`.
    pub fn find(&self, params: &FsFindParams) -> Result<FsFindResult, String> {
        let entry = self.get_or_index(&params.workspace)?;
        let matches = fuzzy::find_files(
            &entry.files,
            &params.query,
            params.glob.as_deref(),
            params.limit,
        );
        Ok(FsFindResult {
            workspace: entry.canonical_str.clone(),
            total_indexed: entry.files.len(),
            fs_gen: entry.fs_gen.load(Ordering::Acquire),
            matches,
        })
    }

    /// Grep across `params.workspace`, accelerating literal >=3-byte queries with the trigram index.
    pub fn grep(&self, params: &FsGrepParams) -> Result<FsGrepResult, String> {
        let entry = self.get_or_index(&params.workspace)?;
        let (candidates_checked, used_trigram_index, hits) =
            trigram::grep_files(&entry.files, &entry.trigram, params)?;
        Ok(FsGrepResult {
            workspace: entry.canonical_str.clone(),
            candidates_checked,
            total_indexed: entry.files.len(),
            used_trigram_index,
            hits,
        })
    }

    /// Query extracted symbols in `params.workspace`.
    pub fn symbols(&self, params: &FsSymbolsParams) -> Result<FsSymbolsResult, String> {
        let entry = self.get_or_index(&params.workspace)?;
        let matched = symbols::filter_symbols(&entry.symbols, params);
        Ok(FsSymbolsResult {
            workspace: entry.canonical_str.clone(),
            total_symbols: entry.symbols.len(),
            symbols: matched,
        })
    }

    /// Return `(indexed_workspaces, total_files, total_symbols)`.
    pub fn stats(&self) -> (usize, usize, usize) {
        let Ok(map) = self.workspaces.read() else {
            return (0, 0, 0);
        };
        let mut total_files = 0usize;
        let mut total_symbols = 0usize;
        for entry in map.values() {
            total_files += entry.files.len();
            total_symbols += entry.symbols.len();
        }
        (map.len(), total_files, total_symbols)
    }

    fn get_or_index(&self, workspace: &str) -> Result<Arc<WorkspaceEntry>, String> {
        self.ensure_indexed(workspace, false)?;
        let root = canonicalize_workspace(workspace)?;
        let map = self
            .workspaces
            .read()
            .map_err(|_| "workspace lock poisoned".to_string())?;
        map.get(&root)
            .cloned()
            .ok_or_else(|| format!("workspace not indexed: {}", root.display()))
    }
}

fn canonicalize_workspace(workspace: &str) -> Result<PathBuf, String> {
    let p = Path::new(workspace);
    std::fs::canonicalize(p)
        .map_err(|e| format!("failed to canonicalize workspace '{workspace}': {e}"))
}

fn normalize_lookup_path(path: &str) -> PathBuf {
    let p = Path::new(path);
    if let Ok(canon) = std::fs::canonicalize(p) {
        return canon;
    }
    // If the file doesn't exist yet (or was just removed), canonicalize the nearest existing ancestor.
    let mut cur = p;
    let mut suffix = Vec::new();
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            suffix.push(name.to_os_string());
        }
        if let Ok(mut canon) = std::fs::canonicalize(parent) {
            for comp in suffix.into_iter().rev() {
                canon.push(comp);
            }
            return canon;
        }
        cur = parent;
    }
    p.to_path_buf()
}

fn find_containing_workspace<'a>(
    map: &'a FxHashMap<PathBuf, Arc<WorkspaceEntry>>,
    target: &Path,
) -> Option<&'a Arc<WorkspaceEntry>> {
    map.values()
        .filter(|entry| target.starts_with(&entry.root))
        .max_by_key(|entry| entry.root.as_os_str().len())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    struct TempWorkspace {
        dir: PathBuf,
    }

    impl TempWorkspace {
        fn new(label: &str) -> Self {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let dir = std::env::temp_dir().join(format!(
                "slim_term_index_test_{label}_{}_{nanos}",
                std::process::id()
            ));
            fs::create_dir_all(&dir).unwrap();
            Self { dir }
        }

        fn write(&self, rel: &str, content: &[u8]) {
            let full = self.dir.join(rel);
            if let Some(parent) = full.parent() {
                fs::create_dir_all(parent).unwrap();
            }
            fs::write(full, content).unwrap();
        }

        fn path_str(&self) -> String {
            self.dir.to_string_lossy().into_owned()
        }
    }

    impl Drop for TempWorkspace {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn test_index_find_grep_symbols_and_fs_gen() {
        let ws = TempWorkspace::new("full");
        ws.write(
            "src/engine.rs",
            b"pub struct AudioEngine {\n    rate: u32,\n}\n\npub async fn start_engine() {\n    println!(\"AudioEngineReady\");\n}\n\nimpl AudioEngine {\n    pub fn stop(&self) {}\n}\n",
        );
        ws.write(
            "app/ViewModel.swift",
            b"@MainActor\npublic final class PlayerViewModel {\n    public func playTrack() {}\n}\npublic actor StreamActor {}\n",
        );
        ws.write(
            "web/api.ts",
            b"export interface TrackInfo { id: string; }\nexport const DEFAULT_TIMEOUT = 5000;\nexport async function fetchTrack() {}\n",
        );
        ws.write(
            "scripts/tool.py",
            b"class Runner:\n    pass\n\nasync def run_job():\n    return 1\n",
        );
        ws.write(
            "cmd/main.go",
            b"package main\ntype Server struct{}\nfunc (s *Server) HandleReq() {}\n",
        );
        ws.write(
            "native/dsp.cpp",
            b"namespace dsp {\nstruct Filter {};\n}\nint process_block(float* x) {\n    return 0;\n}\n",
        );
        // Should be skipped by scanner
        ws.write("target/ignored.rs", b"pub fn should_not_appear() {}\n");
        ws.write("node_modules/pkg/index.js", b"export function nope() {}\n");
        ws.write("bin/blob.dat", &[0u8, 1, 2, 3, 0, 255]);

        let mgr = WorkspaceManager::new();
        let idx = mgr.ensure_indexed(&ws.path_str(), false).unwrap();
        assert_eq!(idx.file_count, 7); // 6 source files + 1 binary file in file list
        assert_eq!(idx.trigram_files, 6); // binary file skipped from trigram index
        assert_eq!(idx.fs_gen, 1);

        let (ws_count, total_files, total_syms) = mgr.stats();
        assert_eq!(ws_count, 1);
        assert_eq!(total_files, 7);
        assert!(total_syms >= 10, "expected >=10 symbols, got {total_syms}");

        // Fuzzy find
        let find_res = mgr
            .find(&FsFindParams {
                workspace: ws.path_str(),
                query: "eng".into(),
                glob: Some("*.rs".into()),
                limit: 10,
            })
            .unwrap();
        assert_eq!(find_res.matches.len(), 1);
        assert_eq!(find_res.matches[0].path, "src/engine.rs");

        // Empty query find
        let all_res = mgr
            .find(&FsFindParams {
                workspace: ws.path_str(),
                query: String::new(),
                glob: None,
                limit: 3,
            })
            .unwrap();
        assert_eq!(all_res.matches.len(), 3);

        // Trigram-accelerated grep
        let grep_res = mgr
            .grep(&FsGrepParams {
                workspace: ws.path_str(),
                pattern: "AudioEngineReady".into(),
                glob: None,
                regex: false,
                case_insensitive: false,
                context_lines: 0,
                limit: 20,
            })
            .unwrap();
        assert!(grep_res.used_trigram_index);
        assert_eq!(grep_res.candidates_checked, 1);
        assert_eq!(grep_res.hits.len(), 1);
        assert_eq!(grep_res.hits[0].path, "src/engine.rs");
        assert_eq!(grep_res.hits[0].line, 6);

        // Regex grep
        let re_res = mgr
            .grep(&FsGrepParams {
                workspace: ws.path_str(),
                pattern: r"Stream\w+".into(),
                glob: Some("*.swift".into()),
                regex: true,
                case_insensitive: false,
                context_lines: 0,
                limit: 20,
            })
            .unwrap();
        assert!(!re_res.used_trigram_index);
        assert_eq!(re_res.hits.len(), 1);
        assert_eq!(re_res.hits[0].path, "app/ViewModel.swift");

        // Symbols query
        let sym_res = mgr
            .symbols(&FsSymbolsParams {
                workspace: ws.path_str(),
                query: Some("player".into()),
                file: None,
                kind: Some("class".into()),
                limit: 10,
            })
            .unwrap();
        assert_eq!(sym_res.symbols.len(), 1);
        assert_eq!(sym_res.symbols[0].name, "PlayerViewModel");

        // fs_gen bump & dirty re-index
        let nested_file = ws.dir.join("src/engine.rs");
        assert_eq!(mgr.fs_gen(&nested_file.to_string_lossy()), 1);
        let bumped = mgr.bump_fs_gen(&nested_file.to_string_lossy());
        assert_eq!(bumped, 2);
        assert_eq!(mgr.fs_gen(&nested_file.to_string_lossy()), 2);

        ws.write("src/added.rs", b"pub fn newly_added() {}\n");
        let re_idx = mgr.ensure_indexed(&ws.path_str(), false).unwrap();
        assert_eq!(re_idx.file_count, 8);
        assert_eq!(re_idx.fs_gen, 2);
    }

    #[test]
    fn test_trigram_chunk_boundary_case_insensitive_short_and_context() {
        let ws = TempWorkspace::new("edge");
        // Place a needle straddling the 32 KiB read buffer boundary.
        let mut big = vec![b'a'; trigram::READ_BUF_SIZE - 2];
        big.extend_from_slice(b"NEEDLE_BOUNDARY\nline_after\n");
        ws.write("large.txt", &big);
        ws.write("short.rs", b"fn x() {\n    let ab = 1;\n    let cd = 2;\n}\n");

        let mgr = WorkspaceManager::new();
        mgr.ensure_indexed(&ws.path_str(), false).unwrap();

        // Case-insensitive trigram match across 32 KiB boundary
        let res = mgr
            .grep(&FsGrepParams {
                workspace: ws.path_str(),
                pattern: "needle_boundary".into(),
                glob: None,
                regex: false,
                case_insensitive: true,
                context_lines: 1,
                limit: 10,
            })
            .unwrap();
        assert!(res.used_trigram_index);
        assert_eq!(res.candidates_checked, 1);
        assert_eq!(res.hits.len(), 2); // matching line + 1 line_after context

        // Short (<3 char) query falls back to direct scan
        let short_res = mgr
            .grep(&FsGrepParams {
                workspace: ws.path_str(),
                pattern: "ab".into(),
                glob: Some("*.rs".into()),
                regex: false,
                case_insensitive: false,
                context_lines: 0,
                limit: 10,
            })
            .unwrap();
        assert!(!short_res.used_trigram_index);
        assert_eq!(short_res.hits.len(), 1);
        assert_eq!(short_res.hits[0].line, 2);
    }

    #[test]
    fn test_lockfiles_skipped_in_trigram_and_fuzzy_basename_boost() {
        let ws = TempWorkspace::new("polish");
        ws.write("src/main.rs", b"fn main() { println!(\"hello\"); }\n");
        ws.write("Sources/App/main.swift", b"print(\"hello\")\n");
        ws.write("modules/audio/init/node.rs", b"pub fn node() {}\n");
        ws.write("src/domain_model.rs", b"pub struct Domain {}\n");
        ws.write("Cargo.lock", b"name = \"UniqueLockfileToken\"\n");
        ws.write("package-lock.json", b"{\"UniqueLockfileToken\": 1}\n");
        ws.write("pnpm-lock.yaml", b"UniqueLockfileToken: 1\n");
        ws.write("yarn.lock", b"UniqueLockfileToken@1.0.0:\n");
        ws.write("Package.resolved", b"UniqueLockfileToken\n");
        ws.write("bun.lock", b"UniqueLockfileToken\n");

        let mgr = WorkspaceManager::new();
        let idx = mgr.ensure_indexed(&ws.path_str(), false).unwrap();
        assert_eq!(idx.file_count, 10); // all 4 source files + 6 lockfiles in path list
        assert_eq!(idx.trigram_files, 4); // all 6 lockfiles skipped from trigram index

        // Lockfiles remain discoverable via fs_find
        let lock_find = mgr
            .find(&FsFindParams {
                workspace: ws.path_str(),
                query: "Cargo.lock".into(),
                glob: None,
                limit: 5,
            })
            .unwrap();
        assert_eq!(lock_find.matches.first().map(|m| m.path.as_str()), Some("Cargo.lock"));

        // Lockfiles produce zero hits in trigram grep
        let lock_grep = mgr
            .grep(&FsGrepParams {
                workspace: ws.path_str(),
                pattern: "UniqueLockfileToken".into(),
                glob: None,
                regex: false,
                case_insensitive: false,
                context_lines: 0,
                limit: 20,
            })
            .unwrap();
        assert!(lock_grep.used_trigram_index);
        assert!(lock_grep.hits.is_empty());

        // Fuzzy find "main" ranks main.rs and main.swift cleanly above scattered/substring matches
        let main_find = mgr
            .find(&FsFindParams {
                workspace: ws.path_str(),
                query: "main".into(),
                glob: None,
                limit: 10,
            })
            .unwrap();
        assert!(main_find.matches.len() >= 2);
        let top2: Vec<&str> = main_find.matches[..2].iter().map(|m| m.path.as_str()).collect();
        assert!(top2.contains(&"src/main.rs"), "expected src/main.rs in top 2, got {top2:?}");
        assert!(
            top2.contains(&"Sources/App/main.swift"),
            "expected Sources/App/main.swift in top 2, got {top2:?}"
        );
    }

    #[test]
    fn test_workspace_manager_is_send_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<WorkspaceManager>();
    }
}
