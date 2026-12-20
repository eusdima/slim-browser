use serde_json::{Value, json};
use slim_term_proto::{
    CtxBundleParams, DaemonRequest, DaemonResponse, ExecBatchParams, ExecRunParams,
    FileLeaseParams, FsBuiltinParams, FsFindParams, FsGrepParams, FsSymbolsParams,
    IndexWorkspaceParams, ProcCtlParams, ProcSubscribeParams, ProcWaitParams, SessionPolicyParams,
    TmuxSendParams, default_socket_path,
};
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() || args[0] == "-h" || args[0] == "--help" {
        print_usage();
        return;
    }

    match args[0].as_str() {
        "mcp" => run_mcp_stdio(),
        "daemon" => cmd_daemon(&args[1..]),
        "index" => cmd_index(&args[1..]),
        "find" => cmd_find(&args[1..]),
        "grep" => cmd_grep(&args[1..]),
        "symbols" => cmd_symbols(&args[1..]),
        "ctx" => cmd_ctx(&args[1..]),
        "builtin" => cmd_builtin(&args[1..]),
        "exec" => cmd_exec(&args[1..]),
        "batch" => cmd_batch(&args[1..]),
        "wait" => cmd_wait(&args[1..]),
        "ctl" => cmd_ctl(&args[1..]),
        "resize" => cmd_resize(&args[1..]),
        "subscribe" => cmd_subscribe(&args[1..]),
        "jobs" => send_and_print(&DaemonRequest::JobsList),
        "tmux" => cmd_tmux(&args[1..]),
        "policy" => cmd_policy(&args[1..]),
        "lease" => cmd_lease(&args[1..]),
        "sessions" => send_and_print(&DaemonRequest::SessionsList),
        "stats" => send_and_print(&DaemonRequest::Stats),
        other => {
            eprintln!("unknown subcommand: {other}");
            print_usage();
            std::process::exit(2);
        }
    }
}

fn print_usage() {
    eprintln!(
        "slim-term — zero-PTY, RAM-indexed execution fabric\n\
         \n\
         Commands:\n\
           daemon start|stop|status\n\
           index <workspace> [--force]\n\
           find <workspace> [query] [--glob <g>] [--limit N]\n\
           grep <workspace> <pattern> [--glob <g>] [--regex] [-i] [--limit N]\n\
           symbols <workspace> [query] [--file <f>] [--kind <k>] [--limit N]\n\
           ctx <workspace> [query] [--grep <pat>] [--symbol <sym>] [--no-git] [--max-tokens N] [--session s] [--context p1,p2]\n\
           builtin <op> [args...] [--session s] [--cwd dir]\n\
           exec <cmd> [--session s1] [--cwd .] [--mode auto|tier0|pipe|pty] [--bg] [--timeout MS] [--label L] [--agent-kind K] [--role R]\n\
           batch <cmd1> <cmd2> ... [--concurrency N] [--cwd dir] [--session s]\n\
           wait <job_id> [--until regex] [--timeout MS]\n\
           ctl <job_id> <action> [data] [--signal N] [--cursor N] [--cols N] [--rows N]\n\
           resize <job_id> <cols> <rows>\n\
           subscribe <job_id> [--cursor N]\n\
           jobs\n\
           tmux list|attach <target> [--label L] [--cols N] [--rows N]|send <target> <text> [--no-enter]\n\
           policy set <session> [--read r1,r2] [--write w1,w2] [--deny c1,c2] [--context p1,p2] [--qos high|normal|background]\n\
           policy get <session>\n\
           lease acquire|release|check|list <session> [paths...]\n\
           sessions\n\
           stats\n\
           mcp"
    );
}

// MARK: - Daemon Connection & Auto-Spawn

fn connect_or_spawn() -> Result<UnixStream, String> {
    let sock = default_socket_path();
    if let Ok(s) = UnixStream::connect(&sock) {
        return Ok(s);
    }
    spawn_daemon()?;
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if let Ok(stream) = UnixStream::connect(&sock) {
            if check_health(&stream) {
                return UnixStream::connect(&sock)
                    .map_err(|e| format!("failed to connect to slim-termd: {e}"));
            }
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    Err(format!("timed out waiting for slim-termd on {sock}"))
}

fn spawn_daemon() -> Result<(), String> {
    let daemon_bin = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("slim-termd")))
        .filter(|p| p.exists())
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|| "slim-termd".to_string());

    Command::new(&daemon_bin)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("failed to spawn {daemon_bin}: {e}"))?;
    Ok(())
}

fn check_health(stream: &UnixStream) -> bool {
    let Ok(mut w) = stream.try_clone() else {
        return false;
    };
    let Ok(line) = serde_json::to_string(&DaemonRequest::Health) else {
        return false;
    };
    if w.write_all(line.as_bytes()).is_err()
        || w.write_all(b"\n").is_err()
        || w.flush().is_err()
    {
        return false;
    }
    let mut reader = BufReader::new(stream);
    let mut resp_line = String::new();
    if reader.read_line(&mut resp_line).is_err() {
        return false;
    }
    serde_json::from_str::<DaemonResponse>(&resp_line)
        .map(|r| r.ok)
        .unwrap_or(false)
}

fn send_request(req: &DaemonRequest) -> Result<DaemonResponse, String> {
    let mut stream = connect_or_spawn()?;
    let payload = serde_json::to_string(req).map_err(|e| e.to_string())?;
    stream
        .write_all(payload.as_bytes())
        .and_then(|_| stream.write_all(b"\n"))
        .and_then(|_| stream.flush())
        .map_err(|e| format!("socket write failed: {e}"))?;

    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader
        .read_line(&mut line)
        .map_err(|e| format!("socket read failed: {e}"))?;
    if line.is_empty() {
        return Err("slim-termd closed connection without response".to_string());
    }
    serde_json::from_str::<DaemonResponse>(&line).map_err(|e| format!("invalid response: {e}"))
}

fn send_and_print(req: &DaemonRequest) {
    match send_request(req) {
        Ok(resp) => {
            println!("{}", serde_json::to_string_pretty(&resp).unwrap());
            if !resp.ok {
                std::process::exit(1);
            }
        }
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    }
}

// MARK: - Subcommands

fn cmd_daemon(args: &[String]) {
    match args.first().map(String::as_str) {
        Some("start") => match connect_or_spawn() {
            Ok(_) => send_and_print(&DaemonRequest::Health),
            Err(e) => {
                eprintln!("error: {e}");
                std::process::exit(1);
            }
        },
        Some("stop") => {
            let sock = default_socket_path();
            if UnixStream::connect(&sock).is_err() {
                println!(r#"{{"ok":true,"status":"not_running"}}"#);
                return;
            }
            send_and_print(&DaemonRequest::Shutdown);
        }
        Some("status") => {
            let sock = default_socket_path();
            match UnixStream::connect(&sock) {
                Ok(_) => send_and_print(&DaemonRequest::Stats),
                Err(_) => {
                    println!(r#"{{"ok":false,"status":"stopped","socket":"{sock}"}}"#);
                    std::process::exit(1);
                }
            }
        }
        _ => {
            eprintln!("usage: slim-term daemon start|stop|status");
            std::process::exit(2);
        }
    }
}

fn cmd_index(args: &[String]) {
    let Some(ws) = args.first() else {
        eprintln!("usage: slim-term index <workspace> [--force]");
        std::process::exit(2);
    };
    let force = args.iter().any(|a| a == "--force");
    send_and_print(&DaemonRequest::IndexWorkspace(IndexWorkspaceParams {
        workspace: ws.clone(),
        force,
    }));
}

fn cmd_find(args: &[String]) {
    let Some(ws) = args.first() else {
        eprintln!("usage: slim-term find <workspace> [query] [--glob <g>] [--limit N]");
        std::process::exit(2);
    };
    let mut query = String::new();
    let mut glob = None;
    let mut limit = 50usize;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--glob" => {
                i += 1;
                glob = args.get(i).cloned();
            }
            "--limit" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    limit = v;
                }
            }
            val if query.is_empty() => query = val.to_string(),
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::FsFind(FsFindParams {
        workspace: ws.clone(),
        query,
        glob,
        limit,
    }));
}

fn cmd_grep(args: &[String]) {
    if args.len() < 2 {
        eprintln!("usage: slim-term grep <workspace> <pattern> [--glob <g>] [--regex] [-i] [--limit N]");
        std::process::exit(2);
    }
    let ws = args[0].clone();
    let pattern = args[1].clone();
    let mut glob = None;
    let mut regex = false;
    let mut case_insensitive = false;
    let mut limit = 100usize;
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--glob" => {
                i += 1;
                glob = args.get(i).cloned();
            }
            "--regex" => regex = true,
            "-i" | "--ignore-case" => case_insensitive = true,
            "--limit" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    limit = v;
                }
            }
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::FsGrep(FsGrepParams {
        workspace: ws,
        pattern,
        glob,
        regex,
        case_insensitive,
        context_lines: 0,
        limit,
    }));
}

fn cmd_symbols(args: &[String]) {
    let Some(ws) = args.first() else {
        eprintln!("usage: slim-term symbols <workspace> [query] [--file <f>] [--kind <k>] [--limit N]");
        std::process::exit(2);
    };
    let mut query = None;
    let mut file = None;
    let mut kind = None;
    let mut limit = 100usize;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--file" => {
                i += 1;
                file = args.get(i).cloned();
            }
            "--kind" => {
                i += 1;
                kind = args.get(i).cloned();
            }
            "--limit" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    limit = v;
                }
            }
            val if query.is_none() => query = Some(val.to_string()),
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::FsSymbols(FsSymbolsParams {
        workspace: ws.clone(),
        query,
        file,
        kind,
        limit,
    }));
}

fn cmd_ctx(args: &[String]) {
    let Some(ws) = args.first() else {
        eprintln!(
            "usage: slim-term ctx <workspace> [query] [--grep <pat>] [--symbol <sym>] [--no-git] [--max-tokens N] [--session s] [--context p1,p2]"
        );
        std::process::exit(2);
    };
    let mut query = None;
    let mut grep = None;
    let mut symbol_query = None;
    let mut include_git = true;
    let mut max_tokens = 4000usize;
    let mut session_id = None;
    let mut context_paths = Vec::new();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--grep" => {
                i += 1;
                grep = args.get(i).cloned();
            }
            "--symbol" => {
                i += 1;
                symbol_query = args.get(i).cloned();
            }
            "--no-git" => include_git = false,
            "--max-tokens" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    max_tokens = v;
                }
            }
            "--session" => {
                i += 1;
                session_id = args.get(i).cloned();
            }
            "--context" => {
                i += 1;
                if let Some(v) = args.get(i) {
                    context_paths.extend(split_csv(v));
                }
            }
            val if query.is_none() => query = Some(val.to_string()),
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::CtxBundle(CtxBundleParams {
        workspace: ws.clone(),
        query,
        grep,
        symbol_query,
        include_git,
        max_tokens,
        session_id,
        context_paths,
    }));
}

fn caller_cwd() -> Option<String> {
    std::env::current_dir()
        .ok()
        .map(|p| p.to_string_lossy().into_owned())
}

fn cmd_builtin(args: &[String]) {
    let Some(op) = args.first() else {
        eprintln!("usage: slim-term builtin <op> [args...] [--session s] [--cwd dir]");
        std::process::exit(2);
    };
    let mut session_id = "default".to_string();
    let mut cwd = None;
    let mut op_args = Vec::new();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--session" => {
                i += 1;
                if let Some(s) = args.get(i) {
                    session_id = s.clone();
                }
            }
            "--cwd" => {
                i += 1;
                cwd = args.get(i).cloned();
            }
            val => op_args.push(val.to_string()),
        }
        i += 1;
    }
    let cwd = cwd.or_else(caller_cwd);
    send_and_print(&DaemonRequest::FsBuiltin(FsBuiltinParams {
        session_id,
        op: op.clone(),
        args: op_args,
        cwd,
    }));
}

fn cmd_exec(args: &[String]) {
    let Some(cmd) = args.first() else {
        eprintln!(
            "usage: slim-term exec <cmd> [--session s1] [--cwd .] [--mode auto|tier0|pipe|pty] [--bg] [--timeout MS] [--label L] [--agent-kind K] [--role R]"
        );
        std::process::exit(2);
    };
    let mut session_id = "default".to_string();
    let mut cwd = None;
    let mut mode = "auto".to_string();
    let mut background = false;
    let mut timeout_ms = 30_000u64;
    let mut cache = true;
    let mut compact = true;
    let mut label = None;
    let mut agent_kind = None;
    let mut role = None;
    let mut extra_args = Vec::new();
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--session" => {
                i += 1;
                if let Some(s) = args.get(i) {
                    session_id = s.clone();
                }
            }
            "--cwd" => {
                i += 1;
                cwd = args.get(i).cloned();
            }
            "--mode" => {
                i += 1;
                if let Some(m) = args.get(i) {
                    mode = m.clone();
                }
            }
            "--bg" | "--background" => background = true,
            "--timeout" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    timeout_ms = v;
                }
            }
            "--no-cache" => cache = false,
            "--no-compact" => compact = false,
            "--label" => {
                i += 1;
                label = args.get(i).cloned();
            }
            "--agent-kind" => {
                i += 1;
                agent_kind = args.get(i).cloned();
            }
            "--role" => {
                i += 1;
                role = args.get(i).cloned();
            }
            val => extra_args.push(val.to_string()),
        }
        i += 1;
    }
    let cwd = cwd.or_else(caller_cwd);
    send_and_print(&DaemonRequest::ExecRun(ExecRunParams {
        session_id,
        cmd: cmd.clone(),
        args: extra_args,
        cwd,
        env: BTreeMap::new(),
        mode,
        timeout_ms,
        cache,
        compact,
        background,
        label,
        agent_kind,
        role,
    }));
}

fn cmd_batch(args: &[String]) {
    let mut concurrency = 16usize;
    let mut cwd = None;
    let mut session_id = "default".to_string();
    let mut cmds = Vec::new();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--concurrency" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    concurrency = v;
                }
            }
            "--cwd" => {
                i += 1;
                cwd = args.get(i).cloned();
            }
            "--session" => {
                i += 1;
                if let Some(s) = args.get(i) {
                    session_id = s.clone();
                }
            }
            val => cmds.push(val.to_string()),
        }
        i += 1;
    }
    if cmds.is_empty() {
        eprintln!("usage: slim-term batch <cmd1> <cmd2> ... [--concurrency N]");
        std::process::exit(2);
    }
    let cwd = cwd.or_else(caller_cwd);
    let jobs = cmds
        .into_iter()
        .map(|cmd| ExecRunParams {
            session_id: session_id.clone(),
            cmd,
            args: Vec::new(),
            cwd: cwd.clone(),
            env: BTreeMap::new(),
            mode: "auto".to_string(),
            timeout_ms: 30_000,
            cache: true,
            compact: true,
            background: false,
            label: None,
            agent_kind: None,
            role: None,
        })
        .collect();
    send_and_print(&DaemonRequest::ExecBatch(ExecBatchParams { jobs, concurrency }));
}

fn cmd_wait(args: &[String]) {
    let Some(job_id) = args.first() else {
        eprintln!("usage: slim-term wait <job_id> [--until regex] [--timeout MS]");
        std::process::exit(2);
    };
    let mut until_regex = None;
    let mut timeout_ms = 30_000u64;
    let mut detect_prompts = true;
    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--until" => {
                i += 1;
                until_regex = args.get(i).cloned();
            }
            "--timeout" => {
                i += 1;
                if let Some(v) = args.get(i).and_then(|s| s.parse().ok()) {
                    timeout_ms = v;
                }
            }
            "--no-prompts" => detect_prompts = false,
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::ProcWait(ProcWaitParams {
        job_id: job_id.clone(),
        until_regex,
        timeout_ms,
        detect_prompts,
    }));
}

fn cmd_ctl(args: &[String]) {
    if args.len() < 2 {
        eprintln!(
            "usage: slim-term ctl <job_id> <action> [data] [--signal N] [--cursor N] [--cols N] [--rows N]"
        );
        std::process::exit(2);
    }
    let job_id = args[0].clone();
    let action = args[1].clone();
    let mut data = None;
    let mut signal = None;
    let mut cursor = None;
    let mut cols = None;
    let mut rows = None;
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--signal" => {
                i += 1;
                signal = args.get(i).and_then(|s| s.parse().ok());
            }
            "--cursor" => {
                i += 1;
                cursor = args.get(i).and_then(|s| s.parse().ok());
            }
            "--cols" => {
                i += 1;
                cols = args.get(i).and_then(|s| s.parse().ok());
            }
            "--rows" => {
                i += 1;
                rows = args.get(i).and_then(|s| s.parse().ok());
            }
            val if data.is_none() => data = Some(val.to_string()),
            _ => {}
        }
        i += 1;
    }
    send_and_print(&DaemonRequest::ProcCtl(ProcCtlParams {
        job_id,
        action,
        data,
        signal,
        cursor,
        cols,
        rows,
    }));
}

fn cmd_resize(args: &[String]) {
    if args.len() < 3 {
        eprintln!("usage: slim-term resize <job_id> <cols> <rows>");
        std::process::exit(2);
    }
    let job_id = args[0].clone();
    let Ok(cols) = args[1].parse::<u16>() else {
        eprintln!("invalid cols: {}", args[1]);
        std::process::exit(2);
    };
    let Ok(rows) = args[2].parse::<u16>() else {
        eprintln!("invalid rows: {}", args[2]);
        std::process::exit(2);
    };
    send_and_print(&DaemonRequest::ProcCtl(ProcCtlParams {
        job_id,
        action: "resize".to_string(),
        data: None,
        signal: None,
        cursor: None,
        cols: Some(cols),
        rows: Some(rows),
    }));
}

fn cmd_subscribe(args: &[String]) {
    let Some(job_id) = args.first() else {
        eprintln!("usage: slim-term subscribe <job_id> [--cursor N]");
        std::process::exit(2);
    };
    let mut cursor = None;
    let mut i = 1;
    while i < args.len() {
        if args[i] == "--cursor" {
            i += 1;
            cursor = args.get(i).and_then(|s| s.parse().ok());
        }
        i += 1;
    }

    let req = DaemonRequest::ProcSubscribe(ProcSubscribeParams {
        job_id: job_id.clone(),
        cursor,
    });
    let mut stream = match connect_or_spawn() {
        Ok(s) => s,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
    };
    let payload = serde_json::to_string(&req).unwrap();
    if let Err(e) = stream
        .write_all(payload.as_bytes())
        .and_then(|_| stream.write_all(b"\n"))
        .and_then(|_| stream.flush())
    {
        eprintln!("error: socket write failed: {e}");
        std::process::exit(1);
    }

    let mut reader = BufReader::new(stream);
    let mut stdout = io::stdout().lock();
    let mut line = String::new();
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) => break,
            Ok(_) => {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if writeln!(stdout, "{trimmed}").is_err() || stdout.flush().is_err() {
                    break;
                }
                if let Ok(v) = serde_json::from_str::<Value>(trimmed) {
                    if v.get("event").and_then(Value::as_str) == Some("exit") {
                        break;
                    }
                    if v.get("ok").and_then(Value::as_bool) == Some(false) {
                        std::process::exit(1);
                    }
                }
            }
            Err(e) => {
                eprintln!("error: socket read failed: {e}");
                std::process::exit(1);
            }
        }
    }
}

fn cmd_tmux(args: &[String]) {
    match args.first().map(String::as_str) {
        Some("list") => send_and_print(&DaemonRequest::TmuxList),
        Some("attach") => {
            let Some(target) = args.get(1) else {
                eprintln!("usage: slim-term tmux attach <target> [--label L] [--cols N] [--rows N]");
                std::process::exit(2);
            };
            let mut label = None;
            let mut cols = None;
            let mut rows = None;
            let mut i = 2;
            while i < args.len() {
                match args[i].as_str() {
                    "--label" => {
                        i += 1;
                        label = args.get(i).cloned();
                    }
                    "--cols" => {
                        i += 1;
                        cols = args.get(i).and_then(|s| s.parse().ok());
                    }
                    "--rows" => {
                        i += 1;
                        rows = args.get(i).and_then(|s| s.parse().ok());
                    }
                    _ => {}
                }
                i += 1;
            }
            send_and_print(&DaemonRequest::TmuxAttach {
                target: target.clone(),
                label,
                cols,
                rows,
            });
        }
        Some("send") => {
            let mut target = None;
            let mut text_parts = Vec::new();
            let mut enter = true;
            for arg in &args[1..] {
                if arg == "--no-enter" {
                    enter = false;
                } else if target.is_none() {
                    target = Some(arg.clone());
                } else {
                    text_parts.push(arg.as_str());
                }
            }
            let Some(target) = target else {
                eprintln!("usage: slim-term tmux send <target> <text> [--no-enter]");
                std::process::exit(2);
            };
            if text_parts.is_empty() {
                eprintln!("usage: slim-term tmux send <target> <text> [--no-enter]");
                std::process::exit(2);
            }
            let text = text_parts.join(" ");
            send_and_print(&DaemonRequest::TmuxSend(TmuxSendParams {
                target,
                text,
                enter,
            }));
        }
        _ => {
            eprintln!("usage: slim-term tmux list|attach <target> [--label L] [--cols N] [--rows N]|send <target> <text> [--no-enter]");
            std::process::exit(2);
        }
    }
}

fn split_csv(raw: &str) -> Vec<String> {
    raw.split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn cmd_policy(args: &[String]) {
    match args.first().map(String::as_str) {
        Some("set") => {
            let Some(session_id) = args.get(1) else {
                eprintln!(
                    "usage: slim-term policy set <session> [--read r1,r2] [--write w1,w2] [--deny c1,c2] [--context p1,p2] [--qos high|normal|background]"
                );
                std::process::exit(2);
            };
            let mut read_roots = Vec::new();
            let mut write_roots = Vec::new();
            let mut deny_cmds = Vec::new();
            let mut context_paths = Vec::new();
            let mut qos = None;
            let mut i = 2;
            while i < args.len() {
                match args[i].as_str() {
                    "--read" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            read_roots.extend(split_csv(v));
                        }
                    }
                    "--write" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            write_roots.extend(split_csv(v));
                        }
                    }
                    "--deny" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            deny_cmds.extend(split_csv(v));
                        }
                    }
                    "--context" => {
                        i += 1;
                        if let Some(v) = args.get(i) {
                            context_paths.extend(split_csv(v));
                        }
                    }
                    "--qos" => {
                        i += 1;
                        qos = args.get(i).cloned();
                    }
                    _ => {}
                }
                i += 1;
            }
            send_and_print(&DaemonRequest::SetSessionPolicy(SessionPolicyParams {
                session_id: session_id.clone(),
                read_roots,
                write_roots,
                deny_cmds,
                context_paths,
                qos,
            }));
        }
        Some("get") => {
            let Some(session_id) = args.get(1) else {
                eprintln!("usage: slim-term policy get <session>");
                std::process::exit(2);
            };
            send_and_print(&DaemonRequest::GetSessionPolicy {
                session_id: session_id.clone(),
            });
        }
        _ => {
            eprintln!(
                "usage:\n  slim-term policy set <session> [--read r1,r2] [--write w1,w2] [--deny c1,c2] [--context p1,p2] [--qos high|normal|background]\n  slim-term policy get <session>"
            );
            std::process::exit(2);
        }
    }
}

fn cmd_lease(args: &[String]) {
    let Some(action) = args.first().map(String::as_str) else {
        eprintln!("usage: slim-term lease acquire|release|check|list <session> [paths...]");
        std::process::exit(2);
    };
    if !matches!(action, "acquire" | "release" | "check" | "list") {
        eprintln!("usage: slim-term lease acquire|release|check|list <session> [paths...]");
        std::process::exit(2);
    }
    let (session_id, paths) = if action == "list" && args.len() < 2 {
        ("default".to_string(), Vec::new())
    } else {
        let Some(sid) = args.get(1) else {
            eprintln!("usage: slim-term lease {action} <session> [paths...]");
            std::process::exit(2);
        };
        (sid.clone(), args[2..].to_vec())
    };
    send_and_print(&DaemonRequest::FileLease(FileLeaseParams {
        action: action.to_string(),
        session_id,
        paths,
    }));
}

// MARK: - JSON-RPC 2.0 MCP Stdio Server

fn run_mcp_stdio() {
    let stdin = io::stdin();
    let mut stdout = io::stdout().lock();

    for line_res in stdin.lock().lines() {
        let Ok(line) = line_res else {
            break;
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let req: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                let err = json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32700, "message": format!("Parse error: {e}") }
                });
                let _ = writeln!(stdout, "{err}");
                let _ = stdout.flush();
                continue;
            }
        };

        let id = req.get("id").cloned();
        let method = req.get("method").and_then(Value::as_str).unwrap_or("");
        let params = req.get("params").cloned().unwrap_or(Value::Null);

        // Notifications have no "id" and must not receive a response
        if id.is_none() || method == "notifications/initialized" {
            continue;
        }
        let id = id.unwrap();

        let response = match method {
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": "2024-11-05",
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "slim-term", "version": "0.1.0" }
                }
            }),
            "ping" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {}
            }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "tools": mcp_tools_schema() }
            }),
            "tools/call" => handle_mcp_tool_call(id, &params),
            _ => json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("Method not found: {method}") }
            }),
        };

        let _ = writeln!(stdout, "{response}");
        let _ = stdout.flush();
    }
}

fn handle_mcp_tool_call(id: Value, params: &Value) -> Value {
    let tool_name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let arguments = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| json!({}));

    let daemon_req: Result<DaemonRequest, String> = match tool_name {
        "ctx_bundle" => serde_json::from_value(arguments)
            .map(DaemonRequest::CtxBundle)
            .map_err(|e| e.to_string()),
        "fs_find" => serde_json::from_value(arguments)
            .map(DaemonRequest::FsFind)
            .map_err(|e| e.to_string()),
        "fs_grep" => serde_json::from_value(arguments)
            .map(DaemonRequest::FsGrep)
            .map_err(|e| e.to_string()),
        "fs_symbols" => serde_json::from_value(arguments)
            .map(DaemonRequest::FsSymbols)
            .map_err(|e| e.to_string()),
        "fs_builtin" => serde_json::from_value(arguments)
            .map(DaemonRequest::FsBuiltin)
            .map_err(|e| e.to_string()),
        "exec_run" => serde_json::from_value(arguments)
            .map(DaemonRequest::ExecRun)
            .map_err(|e| e.to_string()),
        "exec_batch" => serde_json::from_value(arguments)
            .map(DaemonRequest::ExecBatch)
            .map_err(|e| e.to_string()),
        "proc_wait" => serde_json::from_value(arguments)
            .map(DaemonRequest::ProcWait)
            .map_err(|e| e.to_string()),
        "proc_ctl" => serde_json::from_value(arguments)
            .map(DaemonRequest::ProcCtl)
            .map_err(|e| e.to_string()),
        "jobs_list" => Ok(DaemonRequest::JobsList),
        "tmux_list" => Ok(DaemonRequest::TmuxList),
        "tmux_send" => serde_json::from_value(arguments)
            .map(DaemonRequest::TmuxSend)
            .map_err(|e| e.to_string()),
        "session_policy" => match arguments.get("action").and_then(Value::as_str) {
            Some("set") => serde_json::from_value::<SessionPolicyParams>(arguments)
                .map(DaemonRequest::SetSessionPolicy)
                .map_err(|e| e.to_string()),
            Some("get") => {
                let session_id = arguments
                    .get("session_id")
                    .and_then(Value::as_str)
                    .unwrap_or("default")
                    .to_string();
                Ok(DaemonRequest::GetSessionPolicy { session_id })
            }
            Some(other) => Err(format!("session_policy action must be 'set' or 'get', got '{other}'")),
            None => Err("session_policy requires 'action' ('set' or 'get')".to_string()),
        },
        "file_lease" => serde_json::from_value(arguments)
            .map(DaemonRequest::FileLease)
            .map_err(|e| e.to_string()),
        other => Err(format!("unknown tool: {other}")),
    };

    let req = match daemon_req {
        Ok(r) => r,
        Err(e) => {
            return json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32602, "message": format!("Invalid params: {e}") }
            });
        }
    };

    match send_request(&req) {
        Ok(resp) => {
            let text = if resp.ok {
                serde_json::to_string(&resp.data.unwrap_or(Value::Null)).unwrap_or_default()
            } else {
                resp.error.unwrap_or_else(|| "unknown error".to_string())
            };
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "content": [{ "type": "text", "text": text }],
                    "isError": !resp.ok
                }
            })
        }
        Err(e) => json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": {
                "content": [{ "type": "text", "text": e }],
                "isError": true
            }
        }),
    }
}

fn mcp_tools_schema() -> Value {
    json!([
        {
            "name": "ctx_bundle",
            "description": "One-shot workspace context bundle: runs fuzzy file search, symbol lookup, optional grep, and cached git status in parallel under a token budget.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "workspace": { "type": "string" },
                    "query": { "type": "string" },
                    "grep": { "type": "string" },
                    "symbol_query": { "type": "string" },
                    "include_git": { "type": "boolean", "default": true },
                    "max_tokens": { "type": "integer", "default": 4000 },
                    "session_id": { "type": "string" },
                    "context_paths": { "type": "array", "items": { "type": "string" }, "default": [] }
                },
                "required": ["workspace"]
            }
        },
        {
            "name": "fs_find",
            "description": "RAM-indexed fuzzy file finder across a workspace (sub-millisecond, zero fork).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "workspace": { "type": "string" },
                    "query": { "type": "string", "default": "" },
                    "glob": { "type": "string" },
                    "limit": { "type": "integer", "default": 50 }
                },
                "required": ["workspace"]
            }
        },
        {
            "name": "fs_grep",
            "description": "Trigram-accelerated RAM-indexed content search across a workspace.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "workspace": { "type": "string" },
                    "pattern": { "type": "string" },
                    "glob": { "type": "string" },
                    "regex": { "type": "boolean", "default": false },
                    "case_insensitive": { "type": "boolean", "default": false },
                    "context_lines": { "type": "integer", "default": 0 },
                    "limit": { "type": "integer", "default": 100 }
                },
                "required": ["workspace", "pattern"]
            }
        },
        {
            "name": "fs_symbols",
            "description": "RAM-indexed symbol outline and search across a workspace.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "workspace": { "type": "string" },
                    "query": { "type": "string" },
                    "file": { "type": "string" },
                    "kind": { "type": "string" },
                    "limit": { "type": "integer", "default": 100 }
                },
                "required": ["workspace"]
            }
        },
        {
            "name": "fs_builtin",
            "description": "Tier-0 zero-fork in-process filesystem builtin (ls, cat, head, tail, wc, stat, pwd, cd, mkdir, rm, cp, mv, realpath, which, env, echo, tree).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "default": "default" },
                    "op": { "type": "string" },
                    "args": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "cwd": { "type": "string" }
                },
                "required": ["op"]
            }
        },
        {
            "name": "exec_run",
            "description": "Run a command via virtual session with auto Tier-0/Tier-1(posix_spawn+kqueue)/Tier-2(capped PTY), read-only cache, and error-first log compaction.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "session_id": { "type": "string", "default": "default" },
                    "cmd": { "type": "string" },
                    "args": { "type": "array", "items": { "type": "string" }, "default": [] },
                    "cwd": { "type": "string" },
                    "env": { "type": "object", "additionalProperties": { "type": "string" } },
                    "mode": { "type": "string", "enum": ["auto", "tier0", "pipe", "pty"], "default": "auto" },
                    "timeout_ms": { "type": "integer", "default": 30000 },
                    "cache": { "type": "boolean", "default": true },
                    "compact": { "type": "boolean", "default": true },
                    "background": { "type": "boolean", "default": false },
                    "label": { "type": "string" },
                    "agent_kind": { "type": "string", "enum": ["claude", "codex", "agy", "tmux", "shell"] },
                    "role": { "type": "string" }
                },
                "required": ["cmd"]
            }
        },
        {
            "name": "exec_batch",
            "description": "Run multiple exec_run jobs in parallel with bounded concurrency.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "jobs": { "type": "array", "items": { "type": "object" } },
                    "concurrency": { "type": "integer", "default": 16 }
                },
                "required": ["jobs"]
            }
        },
        {
            "name": "proc_wait",
            "description": "Wait for a background job to finish, match a regex, or trigger interactive prompt detection.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "job_id": { "type": "string" },
                    "until_regex": { "type": "string" },
                    "timeout_ms": { "type": "integer", "default": 30000 },
                    "detect_prompts": { "type": "boolean", "default": true }
                },
                "required": ["job_id"]
            }
        },
        {
            "name": "proc_ctl",
            "description": "Control a background job: status, stdin, signal, kill, tail output from a cursor, or resize a PTY.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "job_id": { "type": "string" },
                    "action": { "type": "string", "enum": ["status", "stdin", "signal", "kill", "tail", "resize"] },
                    "data": { "type": "string" },
                    "signal": { "type": "integer" },
                    "cursor": { "type": "integer" },
                    "cols": { "type": "integer" },
                    "rows": { "type": "integer" }
                },
                "required": ["job_id", "action"]
            }
        },
        {
            "name": "jobs_list",
            "description": "List all active and completed background jobs with agent metadata, status, PID, cwd, and prompt state.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "tmux_list",
            "description": "List all active tmux panes across sessions (returns empty list if tmux is not installed or no server is running).",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "tmux_send",
            "description": "Send literal text (and optional Enter) to a tmux pane target.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": { "type": "string" },
                    "text": { "type": "string" },
                    "enter": { "type": "boolean", "default": true }
                },
                "required": ["target", "text"]
            }
        },
        {
            "name": "session_policy",
            "description": "Set or get per-session folder jails (read_roots, write_roots), command deny-list, pinned context paths, and QoS class.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": { "type": "string", "enum": ["set", "get"] },
                    "session_id": { "type": "string" },
                    "read_roots": { "type": "array", "items": { "type": "string" } },
                    "write_roots": { "type": "array", "items": { "type": "string" } },
                    "deny_cmds": { "type": "array", "items": { "type": "string" } },
                    "context_paths": { "type": "array", "items": { "type": "string" } },
                    "qos": { "type": "string", "enum": ["high", "normal", "background"] }
                },
                "required": ["action", "session_id"]
            }
        },
        {
            "name": "file_lease",
            "description": "Sub-10us cooperative file-lease broker across agent sessions: atomic acquire, release, check, or list active file leases.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": { "type": "string", "enum": ["acquire", "release", "check", "list"] },
                    "session_id": { "type": "string" },
                    "paths": { "type": "array", "items": { "type": "string" }, "default": [] }
                },
                "required": ["action", "session_id"]
            }
        }
    ])
}
