pub mod mcp;
pub mod repo;
pub mod shadow;
pub mod worktree;

#[cfg(test)]
mod tests {
    use super::mcp::handle_jsonrpc;
    use super::repo::{
        fast_status, find_git_root, parse_index, read_commit_log, read_head, run_git, verify_diff,
    };
    use super::shadow::{
        add_peer, apply_peer, create_shadow_snapshot, diff_peer, list_peers, remove_peer,
        restore_snapshot, serve_listener, sync_pull, sync_push,
    };
    use super::worktree::spawn_worktree;
    use serde_json::json;
    use std::fs;
    use std::net::TcpListener;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    static TEST_COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempRepo {
        path: PathBuf,
    }

    impl TempRepo {
        fn new(label: &str) -> Self {
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let seq = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "slim-git-test-{label}-{}-{nanos}-{seq}",
                std::process::id()
            ));
            fs::create_dir_all(&dir).unwrap();
            run_git(&dir, &["init", "-b", "main"]).unwrap();
            run_git(&dir, &["config", "user.name", "Slim Tester"]).unwrap();
            run_git(&dir, &["config", "user.email", "tester@slim.local"]).unwrap();
            TempRepo { path: dir }
        }

        fn path(&self) -> &Path {
            &self.path
        }

        fn write(&self, rel: &str, content: &str) {
            let full = self.path.join(rel);
            if let Some(p) = full.parent() {
                fs::create_dir_all(p).unwrap();
            }
            fs::write(full, content).unwrap();
        }

        fn commit_all(&self, msg: &str) {
            run_git(&self.path, &["add", "-A"]).unwrap();
            run_git(&self.path, &["commit", "-m", msg]).unwrap();
        }
    }

    impl Drop for TempRepo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    #[test]
    fn test_read_head_and_packed_refs() {
        let repo = TempRepo::new("head");
        let unborn = read_head(repo.path()).unwrap();
        assert_eq!(unborn.branch, "main");
        assert!(unborn.sha.is_empty());
        assert!(!unborn.detached);

        repo.write("hello.txt", "hello world\n");
        repo.commit_all("initial commit");

        let head = read_head(repo.path()).unwrap();
        assert_eq!(head.branch, "main");
        assert_eq!(head.sha.len(), 40);
        assert_eq!(head.short_sha, &head.sha[..7]);
        assert!(!head.detached);

        // Pack refs and verify packed-refs resolution
        run_git(repo.path(), &["pack-refs", "--all"]).unwrap();
        let packed_head = read_head(repo.path()).unwrap();
        assert_eq!(packed_head.sha, head.sha);

        // Verify find_git_root from a nested subdirectory
        let sub = repo.path().join("a/b/c");
        fs::create_dir_all(&sub).unwrap();
        assert_eq!(find_git_root(&sub).unwrap(), repo.path());
    }

    #[test]
    fn test_parse_index_v2_and_v4() {
        let repo = TempRepo::new("index");
        repo.write("alpha.txt", "aaa\n");
        repo.write("dir/beta.txt", "bbbb\n");
        repo.write("dir/gamma.txt", "ccccc\n");
        repo.commit_all("add three files");

        // Default index v2
        let entries_v2 = parse_index(repo.path()).unwrap();
        let paths_v2: Vec<&str> = entries_v2.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(paths_v2, vec!["alpha.txt", "dir/beta.txt", "dir/gamma.txt"]);

        // Upgrade index to v4 (prefix-compressed paths)
        run_git(repo.path(), &["update-index", "--index-version", "4"]).unwrap();
        let entries_v4 = parse_index(repo.path()).unwrap();
        let paths_v4: Vec<&str> = entries_v4.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(paths_v4, vec!["alpha.txt", "dir/beta.txt", "dir/gamma.txt"]);
        assert_eq!(entries_v4[0].sha1, entries_v2[0].sha1);
        assert_eq!(entries_v4[2].file_size, 6);
    }

    #[test]
    fn test_fast_status_and_commit_log() {
        let repo = TempRepo::new("status");
        repo.write("keep.txt", "original\n");
        repo.write("remove.txt", "bye\n");
        repo.write(".gitignore", "ignored.log\n");
        repo.commit_all("first commit");

        let clean = fast_status(repo.path()).unwrap();
        assert!(clean.clean, "expected clean status, got {:?}", clean);

        // Modify, delete, add untracked, and add ignored
        repo.write("keep.txt", "modified content longer\n");
        fs::remove_file(repo.path().join("remove.txt")).unwrap();
        repo.write("brand_new.txt", "untracked\n");
        repo.write("ignored.log", "should be ignored\n");

        let dirty = fast_status(repo.path()).unwrap();
        assert!(!dirty.clean);
        assert_eq!(dirty.modified, vec!["keep.txt"]);
        assert_eq!(dirty.deleted, vec!["remove.txt"]);
        assert_eq!(dirty.untracked, vec!["brand_new.txt"]);

        // Native loose-object commit log
        repo.commit_all("second commit");
        let log = read_commit_log(repo.path(), 5).unwrap();
        assert_eq!(log.len(), 2);
        assert_eq!(log[0].subject, "second commit");
        assert_eq!(log[1].subject, "first commit");
        assert_eq!(log[0].author, "Slim Tester");
    }

    #[test]
    fn test_shadow_snapshot_and_restore_zero_pollution() {
        let repo = TempRepo::new("shadow");
        repo.write("app.rs", "fn main() { println!(\"v1\"); }\n");
        repo.commit_all("v1");
        let orig_head = read_head(repo.path()).unwrap();

        // Make uncommitted changes + untracked file
        repo.write("app.rs", "fn main() { println!(\"v2-wip\"); }\n");
        repo.write("wip_note.txt", "agent checkpoint\n");

        let snap = create_shadow_snapshot(repo.path(), Some("checkpoint 1")).unwrap();
        assert_eq!(snap.sha.len(), 40);
        assert!(snap.ref_name.starts_with("refs/slim/wip/"));

        // Real HEAD and real index must NOT have moved or staged wip_note.txt!
        let after_head = read_head(repo.path()).unwrap();
        assert_eq!(after_head.sha, orig_head.sha);
        let idx = parse_index(repo.path()).unwrap();
        assert_eq!(idx.len(), 1);
        assert_eq!(idx[0].path, "app.rs");

        // Clobber working tree and restore from shadow snapshot
        repo.write("app.rs", "BROKEN\n");
        restore_snapshot(repo.path(), &snap.sha).unwrap();
        let restored = fs::read_to_string(repo.path().join("app.rs")).unwrap();
        assert_eq!(restored, "fn main() { println!(\"v2-wip\"); }\n");
        let restored_note = fs::read_to_string(repo.path().join("wip_note.txt")).unwrap();
        assert_eq!(restored_note, "agent checkpoint\n");
    }

    #[test]
    fn test_tcp_serve_sync_push_and_sync_pull_roundtrip() {
        let repo_a = TempRepo::new("sync_a");
        repo_a.write("shared.txt", "base\n");
        repo_a.commit_all("base commit");

        // Clone repo_a into repo_b so they share base history
        let repo_b_dir = repo_a.path().with_extension("clone_b");
        run_git(
            repo_a.path().parent().unwrap(),
            &[
                "clone",
                repo_a.path().to_str().unwrap(),
                repo_b_dir.to_str().unwrap(),
            ],
        )
        .unwrap();
        struct DirGuard(PathBuf);
        impl Drop for DirGuard {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _guard_b = DirGuard(repo_b_dir.clone());
        run_git(&repo_b_dir, &["config", "user.name", "Peer B"]).unwrap();
        run_git(&repo_b_dir, &["config", "user.email", "b@slim.local"]).unwrap();

        // Start TCP sync server on repo_b with an ephemeral loopback port
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let server_repo = repo_b_dir.clone();
        std::thread::spawn(move || {
            let _ = serve_listener(&server_repo, listener);
        });

        // Register peer on repo_a and test peer CRUD
        add_peer(repo_a.path(), "box-b", &addr).unwrap();
        assert_eq!(list_peers(repo_a.path()).unwrap().len(), 1);

        // Edit in repo_a (uncommitted!) and sync_push to repo_b
        repo_a.write("shared.txt", "from machine A\n");
        repo_a.write("extra_a.txt", "new file from A\n");
        let push1 = sync_push(repo_a.path(), "box-b").unwrap();
        assert!(!push1.up_to_date);
        assert!(push1.bytes_transferred > 0);

        // Verify repo_b received refs/slim/peers/<host> and can diff/apply it
        let host = super::shadow::local_hostname();
        let d = diff_peer(&repo_b_dir, &host, None).unwrap();
        assert!(d.contains("from machine A"));
        apply_peer(&repo_b_dir, &host).unwrap();
        assert_eq!(
            fs::read_to_string(repo_b_dir.join("shared.txt")).unwrap(),
            "from machine A\n"
        );

        // Now create a shadow snapshot on repo_b and sync_pull it from repo_a!
        fs::write(repo_b_dir.join("from_b.txt"), "hello from B\n").unwrap();
        create_shadow_snapshot(&repo_b_dir, Some("wip on B")).unwrap();

        let pull1 = sync_pull(repo_a.path(), "box-b").unwrap();
        assert!(!pull1.up_to_date);
        assert!(pull1.bytes_transferred > 0);

        // Second pull should be UP_TO_DATE (0 bytes transferred!)
        let pull2 = sync_pull(repo_a.path(), "box-b").unwrap();
        assert!(pull2.up_to_date);
        assert_eq!(pull2.bytes_transferred, 0);

        // Apply peer B's snapshot on repo_a
        apply_peer(repo_a.path(), "box-b").unwrap();
        assert_eq!(
            fs::read_to_string(repo_a.path().join("from_b.txt")).unwrap(),
            "hello from B\n"
        );

        // Remove peer
        assert!(remove_peer(repo_a.path(), "box-b").unwrap());
        assert!(list_peers(repo_a.path()).unwrap().is_empty());
    }

    #[test]
    fn test_mcp_jsonrpc_tools() {
        let repo = TempRepo::new("mcp");
        repo.write("README.md", "# test\n");
        repo.commit_all("init");

        let list_resp = handle_jsonrpc(&json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list"
        }))
        .unwrap();
        let tools = list_resp["result"]["tools"].as_array().unwrap();
        assert_eq!(tools.len(), 11);

        let head_resp = handle_jsonrpc(&json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "git_head",
                "arguments": { "repo": repo.path().to_str().unwrap() }
            }
        }))
        .unwrap();
        assert_eq!(head_resp["result"]["isError"], false);
        let text = head_resp["result"]["content"][0]["text"].as_str().unwrap();
        assert!(text.contains("\"branch\": \"main\""));
    }

    #[test]
    fn test_worktree_no_push_disables_remote_push() {
        let repo = TempRepo::new("wt_nopush");
        repo.write("hello.txt", "hello world\n");
        repo.commit_all("initial commit");

        // Create a bare remote repo and add it as `origin`
        let bare_dir = repo.path().with_extension("bare.git");
        fs::create_dir_all(&bare_dir).unwrap();
        struct DirGuard(PathBuf);
        impl Drop for DirGuard {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _bare_guard = DirGuard(bare_dir.clone());
        run_git(&bare_dir, &["init", "--bare"]).unwrap();
        run_git(
            repo.path(),
            &["remote", "add", "origin", bare_dir.to_str().unwrap()],
        )
        .unwrap();

        // Spawn a `--no-push` APFS CoW worktree
        let wt = spawn_worktree(repo.path(), "worker-nopush", false, true).unwrap();
        assert!(wt.no_push);
        let wt_path = PathBuf::from(&wt.path);

        // Worktree `.git/config` must be a regular file copy, NOT a symlink
        let wt_cfg_meta = fs::symlink_metadata(wt_path.join(".git").join("config")).unwrap();
        assert!(
            !wt_cfg_meta.file_type().is_symlink(),
            "expected copied .git/config in --no-push worktree, found symlink"
        );

        // Pushing from the worktree must fail immediately referencing `DISABLED`
        let push_err = run_git(&wt_path, &["push", "origin", "HEAD:refs/heads/main"])
            .expect_err("expected git push to fail in --no-push worktree");
        assert!(
            push_err.contains("DISABLED"),
            "expected push error to mention DISABLED, got: {push_err}"
        );

        // Main repo's `remote.origin.pushurl` must remain untouched!
        let main_pushurl = run_git(repo.path(), &["config", "--local", "--get", "remote.origin.pushurl"]);
        assert!(
            main_pushurl.is_err(),
            "main repo remote.origin.pushurl should not be modified, got: {main_pushurl:?}"
        );
        let main_cfg = fs::read_to_string(repo.path().join(".git").join("config")).unwrap();
        assert!(!main_cfg.contains("DISABLED"));
    }

    #[test]
    fn test_verify_diff_fails_closed_on_error_and_forbidden_rename() {
        let repo = TempRepo::new("verify_diff");
        let content = "line 1\nline 2\nline 3\nline 4\nline 5\n";
        repo.write("old.txt", content);
        repo.commit_all("base commit");
        let base_sha = read_head(repo.path()).unwrap().sha;

        // Remove old.txt and add new.txt with identical content (would trigger rename detection without --no-renames)
        fs::remove_file(repo.path().join("old.txt")).unwrap();
        repo.write("new.txt", content);
        repo.commit_all("replace old with new");
        let cand_sha = read_head(repo.path()).unwrap().sha;

        // 1. Normal verify_diff passes with `--no-renames`, reporting D old.txt + A new.txt
        let report = verify_diff(repo.path(), &base_sha, &cand_sha, &[]).unwrap();
        assert!(report.ok);
        assert!(report.forbidden_renames_detected.is_empty());
        assert_eq!(report.entries.len(), 2);
        assert!(
            report
                .entries
                .iter()
                .any(|e| e.status == "D" && e.path == "old.txt"),
            "expected D old.txt in {:?}",
            report.entries
        );
        assert!(
            report
                .entries
                .iter()
                .any(|e| e.status == "A" && e.path == "new.txt"),
            "expected A new.txt in {:?}",
            report.entries
        );

        // 2. Forbidden rename ("old.txt", "new.txt") must fail closed!
        let forbidden_err = verify_diff(
            repo.path(),
            &base_sha,
            &cand_sha,
            &[("old.txt".to_string(), "new.txt".to_string())],
        )
        .expect_err("expected forbidden rename to fail closed");
        assert!(
            forbidden_err.contains("old.txt") && forbidden_err.contains("new.txt"),
            "unexpected forbidden rename error: {forbidden_err}"
        );

        // 3. Invalid ref must fail closed!
        let bad_ref_err = verify_diff(repo.path(), &base_sha, "refs/does-not-exist-99999", &[])
            .expect_err("expected invalid ref to fail closed");
        assert!(
            bad_ref_err.contains("failed"),
            "unexpected invalid ref error: {bad_ref_err}"
        );
    }
}
