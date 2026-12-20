use crate::repo::{
    fast_status, find_git_root, git_diff, read_commit_log, read_head, run_git, verify_diff,
};
use crate::shadow::{
    add_peer, apply_peer, create_shadow_snapshot, diff_peer, list_peers, restore_snapshot,
    sync_pull, sync_push,
};
use crate::worktree::{
    detect_conflicts, diff_worktree, gc_worktrees, list_worktrees, merge_worktree,
    remove_worktree, spawn_worktree, warm_pool,
};
use serde_json::{Value, json};
use std::io::{self, BufRead, Write};
use std::path::{Path, PathBuf};

/// Runs the JSON-RPC 2.0 MCP server over stdio.
pub fn run_mcp_server() -> Result<(), String> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());

    for line_res in stdin.lock().lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(e) => return Err(format!("stdin read error: {e}")),
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let req: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                let err_resp = json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32700, "message": format!("parse error: {e}") }
                });
                writeln!(out, "{err_resp}").map_err(|e| e.to_string())?;
                out.flush().map_err(|e| e.to_string())?;
                continue;
            }
        };

        if let Some(resp) = handle_jsonrpc(&req) {
            writeln!(out, "{resp}").map_err(|e| e.to_string())?;
            out.flush().map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

pub fn handle_jsonrpc(req: &Value) -> Option<Value> {
    let id = req.get("id").cloned();
    let method = req.get("method").and_then(|m| m.as_str()).unwrap_or("");

    // Notifications (no id) require no response
    if id.is_none() {
        return None;
    }
    let id = id.unwrap();

    match method {
        "initialize" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "protocolVersion": "2024-11-05",
                "capabilities": { "tools": {} },
                "serverInfo": {
                    "name": "slim-git",
                    "version": env!("CARGO_PKG_VERSION")
                }
            }
        })),
        "ping" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {}
        })),
        "tools/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": { "tools": tool_definitions() }
        })),
        "tools/call" => {
            let params = req.get("params").cloned().unwrap_or(Value::Null);
            let name = params.get("name").and_then(|n| n.as_str()).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or(json!({}));
            let (text, is_error) = match dispatch_tool(name, &args) {
                Ok(v) => (
                    if let Some(s) = v.as_str() {
                        s.to_string()
                    } else {
                        serde_json::to_string_pretty(&v).unwrap_or_else(|_| v.to_string())
                    },
                    false,
                ),
                Err(e) => (e, true),
            };
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "content": [{ "type": "text", "text": text }],
                    "isError": is_error
                }
            }))
        }
        _ => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": format!("method not found: {method}") }
        })),
    }
}

fn tool_definitions() -> Value {
    json!([
        {
            "name": "git_head",
            "description": "Read current branch, SHA, short SHA, and detached state in <50 µs without spawning git.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" }
                }
            }
        },
        {
            "name": "git_status",
            "description": "Fast native working-tree status (<400 µs): modified, deleted, and untracked files.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" }
                }
            }
        },
        {
            "name": "git_diff",
            "description": "Show git diff against working tree, 'staged', 'HEAD', or a peer ref like 'refs/slim/peers/<peer>'.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "target": { "type": "string", "description": "Optional diff target: HEAD, staged, or ref" },
                    "max_chars": { "type": "integer", "description": "Optional max characters to return" }
                }
            }
        },
        {
            "name": "git_log",
            "description": "Read recent commit history via native loose-object zlib reader (with packfile fallback).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "limit": { "type": "integer", "description": "Maximum commits to return (default 10)" }
                }
            }
        },
        {
            "name": "git_snapshot",
            "description": "Create a zero-pollution shadow snapshot on refs/slim/wip/<host> without touching HEAD or index.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "message": { "type": "string", "description": "Optional snapshot message" }
                }
            }
        },
        {
            "name": "git_restore",
            "description": "Restore working tree files from a shadow snapshot ref or commit SHA without moving HEAD.",
            "inputSchema": {
                "type": "object",
                "required": ["target"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "target": { "type": "string", "description": "Ref or commit SHA to restore" }
                }
            }
        },
        {
            "name": "git_commit",
            "description": "Create a real git commit using direct Xcode/Homebrew git (bypassing xcrun shim).",
            "inputSchema": {
                "type": "object",
                "required": ["message"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "message": { "type": "string", "description": "Commit message" },
                    "all": { "type": "boolean", "description": "Stage all changes (git add -A) before committing" }
                }
            }
        },
        {
            "name": "git_sync",
            "description": "Zero-push machine-to-machine shadow sync: push, pull, peers, add_peer, diff_peer, or apply_peer.",
            "inputSchema": {
                "type": "object",
                "required": ["action"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "action": {
                        "type": "string",
                        "enum": ["push", "pull", "peers", "add_peer", "diff_peer", "apply_peer"],
                        "description": "Sync action to perform"
                    },
                    "peer": { "type": "string", "description": "Peer name or host:port / ssh:// address" },
                    "addr": { "type": "string", "description": "Peer address (required for add_peer)" }
                }
            }
        },
        {
            "name": "git_branch",
            "description": "List, create, or switch git branches.",
            "inputSchema": {
                "type": "object",
                "required": ["action"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "action": {
                        "type": "string",
                        "enum": ["list", "create", "switch"],
                        "description": "Branch action"
                    },
                    "name": { "type": "string", "description": "Branch name (for create/switch)" }
                }
            }
        },
        {
            "name": "git_worktree",
            "description": "Zero-byte APFS clonefile(2) worktrees (<1ms from warm pool, ~2ms direct), pre-warmed cache hydration, and <2ms multi-agent conflict radar.",
            "inputSchema": {
                "type": "object",
                "required": ["action"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "action": {
                        "type": "string",
                        "enum": ["spawn", "warm", "list", "conflicts", "diff", "merge", "rm", "gc"]
                    },
                    "name": { "type": "string", "description": "Worktree name (for spawn/diff/merge/rm)" },
                    "with_cache": { "type": "boolean", "description": "Include .build/target/node_modules via 0-byte APFS clonefile" },
                    "no_push": { "type": "boolean", "description": "Copy .git/config and set remote.<name>.pushurl=DISABLED so git push fails in the worktree" },
                    "count": { "type": "integer", "description": "Pool size for warm action (default: 3)" }
                }
            }
        },
        {
            "name": "git_verify_diff",
            "description": "Fail-closed diff verification using git diff --no-renames --raw -z; rejects rename/copy statuses and forbidden delete+add rename pairs.",
            "inputSchema": {
                "type": "object",
                "required": ["base", "candidate"],
                "properties": {
                    "repo": { "type": "string", "description": "Path to git repository (defaults to cwd)" },
                    "base": { "type": "string", "description": "Base git ref or commit SHA" },
                    "candidate": { "type": "string", "description": "Candidate git ref or commit SHA" },
                    "forbidden_renames": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Optional list of 'old_path:new_path' pairs forbidden from appearing as D old_path + A new_path"
                    }
                }
            }
        }
    ])
}

fn resolve_repo_arg(args: &Value) -> Result<PathBuf, String> {
    let p = match args.get("repo").and_then(|v| v.as_str()) {
        Some(s) if !s.is_empty() => PathBuf::from(s),
        _ => PathBuf::from("."),
    };
    find_git_root(&p)
}

fn dispatch_tool(name: &str, args: &Value) -> Result<Value, String> {
    match name {
        "git_head" => {
            let root = resolve_repo_arg(args)?;
            let info = read_head(&root)?;
            serde_json::to_value(info).map_err(|e| e.to_string())
        }
        "git_status" => {
            let root = resolve_repo_arg(args)?;
            let report = fast_status(&root)?;
            serde_json::to_value(report).map_err(|e| e.to_string())
        }
        "git_diff" => {
            let root = resolve_repo_arg(args)?;
            let target = args.get("target").and_then(|v| v.as_str());
            let max_chars = args
                .get("max_chars")
                .and_then(|v| v.as_u64())
                .map(|n| n as usize);
            let diff = git_diff(&root, target, max_chars)?;
            Ok(Value::String(diff))
        }
        "git_log" => {
            let root = resolve_repo_arg(args)?;
            let limit = args
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(10) as usize;
            let commits = read_commit_log(&root, limit)?;
            serde_json::to_value(commits).map_err(|e| e.to_string())
        }
        "git_snapshot" => {
            let root = resolve_repo_arg(args)?;
            let msg = args.get("message").and_then(|v| v.as_str());
            let snap = create_shadow_snapshot(&root, msg)?;
            serde_json::to_value(snap).map_err(|e| e.to_string())
        }
        "git_restore" => {
            let root = resolve_repo_arg(args)?;
            let target = args
                .get("target")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'target'".to_string())?;
            let resolved = restore_snapshot(&root, target)?;
            Ok(json!({ "restored": resolved }))
        }
        "git_commit" => {
            let root = resolve_repo_arg(args)?;
            let msg = args
                .get("message")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'message'".to_string())?;
            let all = args.get("all").and_then(|v| v.as_bool()).unwrap_or(false);
            if all {
                run_git(&root, &["add", "-A"])?;
            }
            let out = run_git(&root, &["commit", "-m", msg])?;
            let head = read_head(&root)?;
            Ok(json!({
                "sha": head.sha,
                "short_sha": head.short_sha,
                "branch": head.branch,
                "output": out.trim()
            }))
        }
        "git_sync" => {
            let root = resolve_repo_arg(args)?;
            let action = args
                .get("action")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'action'".to_string())?;
            handle_sync_tool(&root, action, args)
        }
        "git_branch" => {
            let root = resolve_repo_arg(args)?;
            let action = args
                .get("action")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'action'".to_string())?;
            handle_branch_tool(&root, action, args)
        }
        "git_worktree" => {
            let root = resolve_repo_arg(args)?;
            let action = args
                .get("action")
                .and_then(|v| v.as_str())
                .unwrap_or("list");
            let with_cache = args.get("with_cache").and_then(|v| v.as_bool()).unwrap_or(false);
            let no_push = args.get("no_push").and_then(|v| v.as_bool()).unwrap_or(false);
            match action {
                "spawn" => {
                    let name = args.get("name").and_then(|v| v.as_str()).ok_or("missing 'name'")?;
                    serde_json::to_value(spawn_worktree(&root, name, with_cache, no_push)?)
                        .map_err(|e| e.to_string())
                }
                "warm" => {
                    let count = args.get("count").and_then(|v| v.as_u64()).unwrap_or(3) as usize;
                    let n = warm_pool(&root, count, with_cache, no_push)?;
                    Ok(json!({ "warmed": n, "with_cache": with_cache, "no_push": no_push }))
                }
                "list" => serde_json::to_value(list_worktrees(&root)?).map_err(|e| e.to_string()),
                "conflicts" => serde_json::to_value(detect_conflicts(&root)?).map_err(|e| e.to_string()),
                "diff" => {
                    let name = args.get("name").and_then(|v| v.as_str()).ok_or("missing 'name'")?;
                    Ok(Value::String(diff_worktree(&root, name, 32_000)?))
                }
                "merge" => {
                    let name = args.get("name").and_then(|v| v.as_str()).ok_or("missing 'name'")?;
                    serde_json::to_value(merge_worktree(&root, name)?).map_err(|e| e.to_string())
                }
                "rm" => {
                    let name = args.get("name").and_then(|v| v.as_str()).ok_or("missing 'name'")?;
                    remove_worktree(&root, name)?;
                    Ok(json!({ "removed": name }))
                }
                "gc" => Ok(json!({ "removed": gc_worktrees(&root)? })),
                _ => Err(format!("unknown git_worktree action: {action}")),
            }
        }
        "git_verify_diff" => {
            let root = resolve_repo_arg(args)?;
            let base = args
                .get("base")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'base'".to_string())?;
            let candidate = args
                .get("candidate")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing required argument 'candidate'".to_string())?;
            let mut forbidden: Vec<(String, String)> = Vec::new();
            if let Some(arr) = args.get("forbidden_renames").and_then(|v| v.as_array()) {
                for item in arr {
                    if let Some(spec) = item.as_str() {
                        let (old_p, new_p) = spec.split_once(':').ok_or_else(|| {
                            format!("invalid forbidden_renames entry '{spec}': expected 'old:new'")
                        })?;
                        if old_p.is_empty() || new_p.is_empty() {
                            return Err(format!(
                                "invalid forbidden_renames entry '{spec}': empty path"
                            ));
                        }
                        forbidden.push((old_p.to_string(), new_p.to_string()));
                    } else if let Some(pair) = item.as_array()
                        && pair.len() == 2
                        && let (Some(old_p), Some(new_p)) = (pair[0].as_str(), pair[1].as_str())
                    {
                        if old_p.is_empty() || new_p.is_empty() {
                            return Err("invalid forbidden_renames pair: empty path".to_string());
                        }
                        forbidden.push((old_p.to_string(), new_p.to_string()));
                    } else {
                        return Err(format!(
                            "invalid forbidden_renames entry: {item} (expected 'old:new')"
                        ));
                    }
                }
            }
            let report = verify_diff(&root, base, candidate, &forbidden)?;
            serde_json::to_value(report).map_err(|e| e.to_string())
        }
        _ => Err(format!("unknown tool: {name}")),
    }
}

fn handle_sync_tool(root: &Path, action: &str, args: &Value) -> Result<Value, String> {
    match action {
        "peers" => {
            let peers = list_peers(root)?;
            serde_json::to_value(peers).map_err(|e| e.to_string())
        }
        "add_peer" => {
            let peer = args
                .get("peer")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'peer' for add_peer".to_string())?;
            let addr = args
                .get("addr")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'addr' for add_peer".to_string())?;
            let added = add_peer(root, peer, addr)?;
            serde_json::to_value(added).map_err(|e| e.to_string())
        }
        "push" => {
            let peer = args
                .get("peer")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'peer' for push".to_string())?;
            let res = sync_push(root, peer)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }
        "pull" => {
            let peer = args
                .get("peer")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'peer' for pull".to_string())?;
            let res = sync_pull(root, peer)?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }
        "diff_peer" => {
            let peer = args
                .get("peer")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'peer' for diff_peer".to_string())?;
            let diff = diff_peer(root, peer, Some(32_000))?;
            Ok(Value::String(diff))
        }
        "apply_peer" => {
            let peer = args
                .get("peer")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'peer' for apply_peer".to_string())?;
            let sha = apply_peer(root, peer)?;
            Ok(json!({ "applied_peer": peer, "sha": sha }))
        }
        _ => Err(format!("unknown git_sync action: {action}")),
    }
}

fn handle_branch_tool(root: &Path, action: &str, args: &Value) -> Result<Value, String> {
    match action {
        "list" => {
            let out = run_git(
                root,
                &["for-each-ref", "--format=%(refname:short)", "refs/heads"],
            )?;
            let head = read_head(root)?;
            let branches: Vec<String> = out
                .lines()
                .filter(|l| !l.is_empty())
                .map(|l| l.to_string())
                .collect();
            Ok(json!({ "current": head.branch, "branches": branches }))
        }
        "create" => {
            let name = args
                .get("name")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'name' for branch create".to_string())?;
            run_git(root, &["checkout", "-b", name])?;
            Ok(json!({ "created_and_switched": name }))
        }
        "switch" => {
            let name = args
                .get("name")
                .and_then(|v| v.as_str())
                .ok_or_else(|| "missing 'name' for branch switch".to_string())?;
            run_git(root, &["checkout", name])?;
            Ok(json!({ "switched": name }))
        }
        _ => Err(format!("unknown git_branch action: {action}")),
    }
}
