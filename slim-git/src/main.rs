use slim_git::mcp::run_mcp_server;
use slim_git::repo::{
    fast_status, find_git_root, git_diff, read_commit_log, read_head, run_git, verify_diff,
};
use slim_git::shadow::{
    add_peer, apply_peer, create_shadow_snapshot, diff_peer, list_peers, remove_peer,
    restore_snapshot, serve, sync_pull, sync_push,
};
use slim_git::worktree::{
    detect_conflicts, diff_worktree, gc_worktrees, list_worktrees, merge_worktree,
    remove_worktree, spawn_worktree, warm_pool,
};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

fn print_usage() {
    eprintln!(
        "slim-git {} — <1 ms native Git client, Shadow Sync & Agentic MCP server

USAGE:
  slim-git head [--json]
  slim-git status [--json]
  slim-git log [-n <count>] [--json]
  slim-git diff [target]
  slim-git verify-diff <base> <cand> [--forbid-rename old:new] [--json]
  slim-git snapshot [message]
  slim-git restore <ref_or_sha>
  slim-git commit -m <message> [-a]
  slim-git peer add <name> <host:port|ssh://user@host/path>
  slim-git peer list
  slim-git peer remove <name>
  slim-git serve [--port 9449] [--repo <path>]
  slim-git sync [push|pull|diff|apply] <peer>
  slim-git watch <peer> [--interval 5]
  slim-git wt spawn <name> [--with-cache] [--no-push] [--json]
  slim-git wt warm [count] [--with-cache] [--no-push]
  slim-git wt list|conflicts|diff <name>|merge <name>|rm <name>|gc [--json]
  slim-git mcp",
        env!("CARGO_PKG_VERSION")
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() || matches!(args[0].as_str(), "-h" | "--help" | "help") {
        print_usage();
        return ExitCode::SUCCESS;
    }
    if matches!(args[0].as_str(), "-V" | "--version") {
        println!("slim-git {}", env!("CARGO_PKG_VERSION"));
        return ExitCode::SUCCESS;
    }

    if let Err(e) = run(&args) {
        eprintln!("error: {e}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

fn run(args: &[String]) -> Result<(), String> {
    let sub = args[0].as_str();
    let rest = &args[1..];
    let want_json = rest.iter().any(|a| a == "--json");

    match sub {
        "mcp" => run_mcp_server(),
        "head" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let info = read_head(&root)?;
            if want_json {
                println!("{}", serde_json::to_string_pretty(&info).unwrap());
            } else if info.detached {
                println!("HEAD detached at {}", info.short_sha);
            } else if info.short_sha.is_empty() {
                println!("{} (unborn)", info.branch);
            } else {
                println!("{} {}", info.branch, info.short_sha);
            }
            Ok(())
        }
        "status" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let st = fast_status(&root)?;
            if want_json {
                println!("{}", serde_json::to_string_pretty(&st).unwrap());
            } else {
                println!(
                    "On {} ({}) [{} µs]",
                    st.branch,
                    if st.short_sha.is_empty() {
                        "unborn"
                    } else {
                        &st.short_sha
                    },
                    st.duration_us
                );
                if st.clean {
                    println!("working tree clean");
                } else {
                    for f in &st.modified {
                        println!(" M {f}");
                    }
                    for f in &st.deleted {
                        println!(" D {f}");
                    }
                    for f in &st.untracked {
                        println!("?? {f}");
                    }
                }
            }
            Ok(())
        }
        "log" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let mut limit = 10usize;
            let mut i = 0;
            while i < rest.len() {
                if rest[i] == "-n" && i + 1 < rest.len() {
                    limit = rest[i + 1]
                        .parse()
                        .map_err(|_| format!("invalid -n value: {}", rest[i + 1]))?;
                    i += 2;
                } else if let Some(n_str) = rest[i].strip_prefix("-n") {
                    limit = n_str
                        .parse()
                        .map_err(|_| format!("invalid -n value: {n_str}"))?;
                    i += 1;
                } else {
                    i += 1;
                }
            }
            let commits = read_commit_log(&root, limit)?;
            if want_json {
                println!("{}", serde_json::to_string_pretty(&commits).unwrap());
            } else {
                for c in commits {
                    println!("{} {} ({})", c.short_sha, c.subject, c.author);
                }
            }
            Ok(())
        }
        "diff" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let target = rest.first().map(|s| s.as_str());
            let out = git_diff(&root, target, None)?;
            print!("{out}");
            Ok(())
        }
        "verify-diff" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let mut positional: Vec<String> = Vec::new();
            let mut forbidden: Vec<(String, String)> = Vec::new();
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--json" => {
                        i += 1;
                    }
                    "--forbid-rename" => {
                        if i + 1 >= rest.len() {
                            return Err("missing argument after --forbid-rename (expected old:new)".to_string());
                        }
                        let spec = &rest[i + 1];
                        let (old_p, new_p) = spec.split_once(':').ok_or_else(|| {
                            format!("invalid --forbid-rename '{spec}': expected old:new")
                        })?;
                        if old_p.is_empty() || new_p.is_empty() {
                            return Err(format!("invalid --forbid-rename '{spec}': empty path"));
                        }
                        forbidden.push((old_p.to_string(), new_p.to_string()));
                        i += 2;
                    }
                    other if other.starts_with("--forbid-rename=") => {
                        let spec = &other["--forbid-rename=".len()..];
                        let (old_p, new_p) = spec.split_once(':').ok_or_else(|| {
                            format!("invalid --forbid-rename '{spec}': expected old:new")
                        })?;
                        if old_p.is_empty() || new_p.is_empty() {
                            return Err(format!("invalid --forbid-rename '{spec}': empty path"));
                        }
                        forbidden.push((old_p.to_string(), new_p.to_string()));
                        i += 1;
                    }
                    other if other.starts_with('-') => {
                        return Err(format!("unknown verify-diff flag: {other}"));
                    }
                    other => {
                        positional.push(other.to_string());
                        i += 1;
                    }
                }
            }
            if positional.len() != 2 {
                return Err(
                    "usage: slim-git verify-diff <base> <cand> [--forbid-rename old:new] [--json]"
                        .to_string(),
                );
            }
            let report = verify_diff(&root, &positional[0], &positional[1], &forbidden)?;
            if want_json {
                println!("{}", serde_json::to_string_pretty(&report).unwrap());
            } else {
                println!(
                    "verify-diff OK: {}..{} ({} entries)",
                    report.base,
                    report.candidate,
                    report.entries.len()
                );
                for e in &report.entries {
                    println!("  {} {}", e.status, e.path);
                }
            }
            Ok(())
        }
        "snapshot" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let msg = if rest.is_empty() {
                None
            } else {
                Some(rest.join(" "))
            };
            let snap = create_shadow_snapshot(&root, msg.as_deref())?;
            if want_json {
                println!("{}", serde_json::to_string_pretty(&snap).unwrap());
            } else {
                println!(
                    "snapshot {} -> {} ({} ms)",
                    snap.ref_name, snap.short_sha, snap.duration_ms
                );
            }
            Ok(())
        }
        "restore" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let target = rest
                .first()
                .ok_or_else(|| "usage: slim-git restore <ref_or_sha>".to_string())?;
            let sha = restore_snapshot(&root, target)?;
            println!("restored working tree from {target} ({})", &sha[..7.min(sha.len())]);
            Ok(())
        }
        "commit" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let mut msg: Option<String> = None;
            let mut all = false;
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "-a" | "--all" => {
                        all = true;
                        i += 1;
                    }
                    "-m" | "--message" => {
                        if i + 1 >= rest.len() {
                            return Err("missing argument after -m".to_string());
                        }
                        msg = Some(rest[i + 1].clone());
                        i += 2;
                    }
                    other => {
                        return Err(format!("unknown commit flag: {other}"));
                    }
                }
            }
            let message = msg.ok_or_else(|| "usage: slim-git commit -m <msg> [-a]".to_string())?;
            if all {
                run_git(&root, &["add", "-A"])?;
            }
            let out = run_git(&root, &["commit", "-m", &message])?;
            print!("{out}");
            Ok(())
        }
        "peer" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let action = rest
                .first()
                .map(|s| s.as_str())
                .ok_or_else(|| "usage: slim-git peer add|list|remove".to_string())?;
            match action {
                "add" => {
                    if rest.len() < 3 {
                        return Err("usage: slim-git peer add <name> <addr>".to_string());
                    }
                    let p = add_peer(&root, &rest[1], &rest[2])?;
                    println!("added peer {} -> {}", p.name, p.addr);
                    Ok(())
                }
                "list" => {
                    let peers = list_peers(&root)?;
                    if peers.is_empty() {
                        println!("no peers configured");
                    } else {
                        for p in peers {
                            println!("{} -> {}", p.name, p.addr);
                        }
                    }
                    Ok(())
                }
                "remove" | "rm" => {
                    if rest.len() < 2 {
                        return Err("usage: slim-git peer remove <name>".to_string());
                    }
                    if remove_peer(&root, &rest[1])? {
                        println!("removed peer {}", rest[1]);
                    } else {
                        println!("peer {} not found", rest[1]);
                    }
                    Ok(())
                }
                _ => Err(format!("unknown peer subcommand: {action}")),
            }
        }
        "serve" => {
            let mut port: u16 = 9449;
            let mut repo_path = PathBuf::from(".");
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--port" | "-p" => {
                        if i + 1 >= rest.len() {
                            return Err("missing port number".to_string());
                        }
                        port = rest[i + 1]
                            .parse()
                            .map_err(|_| format!("invalid port: {}", rest[i + 1]))?;
                        i += 2;
                    }
                    "--repo" | "-r" => {
                        if i + 1 >= rest.len() {
                            return Err("missing repo path".to_string());
                        }
                        repo_path = PathBuf::from(&rest[i + 1]);
                        i += 2;
                    }
                    other => return Err(format!("unknown serve flag: {other}")),
                }
            }
            let root = find_git_root(&repo_path)?;
            serve(&root, port)
        }
        "sync" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let (action, peer) = match rest {
                [act, p, ..] if matches!(act.as_str(), "push" | "pull" | "diff" | "apply") => {
                    (act.as_str(), p.as_str())
                }
                [p] => ("push", p.as_str()),
                _ => return Err("usage: slim-git sync [push|pull|diff|apply] <peer>".to_string()),
            };
            match action {
                "push" => {
                    let res = sync_push(&root, peer)?;
                    if res.up_to_date {
                        println!("{} already up-to-date ({})", res.peer, &res.sha[..7.min(res.sha.len())]);
                    } else {
                        println!(
                            "pushed {} -> {} ({} bytes, {} ms)",
                            res.ref_name, res.peer, res.bytes_transferred, res.duration_ms
                        );
                    }
                }
                "pull" => {
                    let res = sync_pull(&root, peer)?;
                    if res.up_to_date {
                        println!("{} already up-to-date ({})", res.peer, &res.sha[..7.min(res.sha.len())]);
                    } else {
                        println!(
                            "pulled {} -> {} ({} bytes, {} ms)",
                            res.peer, res.ref_name, res.bytes_transferred, res.duration_ms
                        );
                    }
                }
                "diff" => {
                    let d = diff_peer(&root, peer, None)?;
                    print!("{d}");
                }
                "apply" => {
                    let sha = apply_peer(&root, peer)?;
                    println!("applied peer {peer} ({})", &sha[..7.min(sha.len())]);
                }
                _ => unreachable!(),
            }
            Ok(())
        }
        "watch" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let mut peer: Option<String> = None;
            let mut interval_secs: u64 = 5;
            let mut i = 0;
            while i < rest.len() {
                match rest[i].as_str() {
                    "--interval" | "-i" => {
                        if i + 1 >= rest.len() {
                            return Err("missing interval seconds".to_string());
                        }
                        interval_secs = rest[i + 1]
                            .parse()
                            .map_err(|_| format!("invalid interval: {}", rest[i + 1]))?;
                        i += 2;
                    }
                    other if peer.is_none() => {
                        peer = Some(other.to_string());
                        i += 1;
                    }
                    other => return Err(format!("unknown watch argument: {other}")),
                }
            }
            let peer = peer.ok_or_else(|| "usage: slim-git watch <peer> [--interval 5]".to_string())?;
            eprintln!("watching {} -> syncing to {} every {}s", root.display(), peer, interval_secs);
            loop {
                match sync_push(&root, &peer) {
                    Ok(res) if !res.up_to_date => {
                        eprintln!(
                            "synced {} ({} bytes, {} ms)",
                            &res.sha[..7.min(res.sha.len())],
                            res.bytes_transferred,
                            res.duration_ms
                        );
                    }
                    Ok(_) => {}
                    Err(e) => eprintln!("watch sync error: {e}"),
                }
                std::thread::sleep(Duration::from_secs(interval_secs));
            }
        }
        "wt" | "worktree" => {
            let root = find_git_root(&PathBuf::from("."))?;
            let action = rest.first().map(|s| s.as_str()).unwrap_or("list");
            let with_cache = rest.iter().any(|a| a == "--with-cache");
            let no_push = rest.iter().any(|a| a == "--no-push");
            match action {
                "spawn" => {
                    let name = rest.get(1).ok_or_else(|| {
                        "usage: slim-git wt spawn <name> [--with-cache] [--no-push]".to_string()
                    })?;
                    let info = spawn_worktree(&root, name, with_cache, no_push)?;
                    if want_json {
                        println!("{}", serde_json::to_string_pretty(&info).unwrap());
                    } else {
                        println!(
                            "Spawned CoW worktree '{}' at {} ({} µs, pool={}, cache={}, no_push={})",
                            info.name,
                            info.path,
                            info.duration_us,
                            info.from_pool,
                            info.with_cache,
                            info.no_push
                        );
                    }
                    Ok(())
                }
                "warm" => {
                    let count: usize = rest.get(1).and_then(|s| s.parse().ok()).unwrap_or(3);
                    let created = warm_pool(&root, count, with_cache, no_push)?;
                    println!(
                        "Warmed {created} APFS CoW worktree slot(s) (cache={with_cache}, no_push={no_push})"
                    );
                    Ok(())
                }
                "list" => {
                    let list = list_worktrees(&root)?;
                    if want_json {
                        println!("{}", serde_json::to_string_pretty(&list).unwrap());
                    } else if list.is_empty() {
                        println!("No active slim-git worktrees.");
                    } else {
                        for wt in list {
                            println!(
                                "{:<16} dirty={:<3} cache={:<5} {}",
                                wt.name, wt.dirty_files, wt.with_cache, wt.path
                            );
                        }
                    }
                    Ok(())
                }
                "conflicts" => {
                    let rep = detect_conflicts(&root)?;
                    if want_json {
                        println!("{}", serde_json::to_string_pretty(&rep).unwrap());
                    } else if rep.conflicts.is_empty() {
                        println!(
                            "0 conflicts across {} worktree(s) [{} µs]",
                            rep.worktrees_scanned, rep.duration_us
                        );
                    } else {
                        println!(
                            "{} conflict(s) across {} worktree(s) [{} µs]:",
                            rep.conflicts.len(),
                            rep.worktrees_scanned,
                            rep.duration_us
                        );
                        for c in rep.conflicts {
                            println!("  {} -> [{}]", c.path, c.worktrees.join(", "));
                        }
                    }
                    Ok(())
                }
                "diff" => {
                    let name = rest.get(1).ok_or_else(|| "usage: slim-git wt diff <name>".to_string())?;
                    let d = diff_worktree(&root, name, 64_000)?;
                    print!("{d}");
                    Ok(())
                }
                "merge" => {
                    let name = rest.get(1).ok_or_else(|| "usage: slim-git wt merge <name>".to_string())?;
                    let rep = merge_worktree(&root, name)?;
                    if want_json {
                        println!("{}", serde_json::to_string_pretty(&rep).unwrap());
                    } else {
                        println!(
                            "Merged '{}' ({} copied, {} deleted) in {} µs",
                            rep.worktree,
                            rep.copied_files.len(),
                            rep.deleted_files.len(),
                            rep.duration_us
                        );
                    }
                    Ok(())
                }
                "rm" | "remove" => {
                    let name = rest.get(1).ok_or_else(|| "usage: slim-git wt rm <name>".to_string())?;
                    remove_worktree(&root, name)?;
                    println!("Removed worktree '{name}'");
                    Ok(())
                }
                "gc" => {
                    let n = gc_worktrees(&root)?;
                    println!("Removed {n} worktree(s) / pool dir(s)");
                    Ok(())
                }
                other => Err(format!("unknown wt action: {other}")),
            }
        }
        other => Err(format!("unknown command: {other} (run `slim-git --help`)")),
    }
}
