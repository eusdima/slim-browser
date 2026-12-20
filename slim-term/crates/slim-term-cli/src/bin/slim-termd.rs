use slim_term_exec::ExecEngine;
use slim_term_index::WorkspaceManager;
use slim_term_proto::{
    CtxBundleParams, CtxBundleResult, DaemonRequest, DaemonResponse, ExecRunParams, FsFindParams,
    FsGrepParams, FsSymbolsParams, default_socket_path,
};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

fn main() {
    ExecEngine::raise_fd_limit();

    let sock_path = parse_socket_arg().unwrap_or_else(default_socket_path);

    // If a live daemon is already bound to this socket, exit cleanly.
    if UnixStream::connect(&sock_path).is_ok() {
        eprintln!("slim-termd already listening on {sock_path}");
        return;
    }
    if Path::new(&sock_path).exists() {
        let _ = std::fs::remove_file(&sock_path);
    }

    let listener = match UnixListener::bind(&sock_path) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("slim-termd: failed to bind {sock_path}: {e}");
            std::process::exit(1);
        }
    };

    let index = Arc::new(WorkspaceManager::new());
    let engine = Arc::new(ExecEngine::new(Arc::clone(&index)));
    let sock_arc = Arc::new(sock_path);

    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                let idx = Arc::clone(&index);
                let eng = Arc::clone(&engine);
                let sp = Arc::clone(&sock_arc);
                std::thread::spawn(move || {
                    handle_client(stream, &idx, &eng, &sp);
                });
            }
            Err(e) => {
                eprintln!("slim-termd accept error: {e}");
            }
        }
    }
}

fn parse_socket_arg() -> Option<String> {
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        if a == "--socket" {
            return args.next();
        }
    }
    None
}

fn handle_client(
    stream: UnixStream,
    index: &WorkspaceManager,
    engine: &ExecEngine,
    sock_path: &str,
) {
    let Ok(mut writer) = stream.try_clone() else {
        return;
    };
    let mut reader = BufReader::new(stream);
    let mut line = String::new();

    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let start = Instant::now();
        let req: DaemonRequest = match serde_json::from_str(trimmed) {
            Ok(r) => r,
            Err(e) => {
                let resp = DaemonResponse::err(
                    start.elapsed().as_micros() as u64,
                    format!("invalid request JSON: {e}"),
                );
                let _ = write_response(&mut writer, &resp);
                continue;
            }
        };

        let is_shutdown = matches!(req, DaemonRequest::Shutdown);
        let resp = dispatch_request(req, index, engine, start);
        let _ = write_response(&mut writer, &resp);

        if is_shutdown {
            engine.shutdown();
            let _ = std::fs::remove_file(sock_path);
            std::process::exit(0);
        }
    }
}

fn write_response(writer: &mut UnixStream, resp: &DaemonResponse) -> std::io::Result<()> {
    let json = serde_json::to_string(resp).unwrap_or_else(|_| {
        r#"{"ok":false,"duration_us":0,"error":"serialization error"}"#.to_string()
    });
    writer.write_all(json.as_bytes())?;
    writer.write_all(b"\n")?;
    writer.flush()
}

fn dispatch_request(
    req: DaemonRequest,
    index: &WorkspaceManager,
    engine: &ExecEngine,
    start: Instant,
) -> DaemonResponse {
    let dur = || start.elapsed().as_micros() as u64;

    match req {
        DaemonRequest::Health => {
            let res = serde_json::json!({ "status": "ok", "pid": std::process::id() });
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::Stats => {
            let res = engine.stats();
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::Shutdown => {
            let res = serde_json::json!({ "shutting_down": true });
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::IndexWorkspace(p) => match index.ensure_indexed(&p.workspace, p.force) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::FsFind(p) => match index.find(&p) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::FsGrep(p) => match index.grep(&p) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::FsSymbols(p) => match index.symbols(&p) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::FsBuiltin(p) => {
            let res = engine.run_builtin(&p);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::CtxBundle(p) => match build_ctx_bundle(&p, index, engine) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::ExecRun(p) => {
            let res = engine.exec_run(&p);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::ExecBatch(p) => {
            let res = engine.exec_batch(&p);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::ProcWait(p) => match engine.proc_wait(&p) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::ProcCtl(p) => match engine.proc_ctl(&p) {
            Ok(res) => DaemonResponse::success(dur(), &res),
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::SessionsList => {
            let res = engine.sessions_list();
            DaemonResponse::success(dur(), &res)
        }
    }
}

fn build_ctx_bundle(
    params: &CtxBundleParams,
    index: &WorkspaceManager,
    engine: &ExecEngine,
) -> Result<CtxBundleResult, String> {
    // Ensure workspace is indexed before parallel queries
    let idx_info = index.ensure_indexed(&params.workspace, false)?;
    let ws = idx_info.workspace.clone();

    let find_params = FsFindParams {
        workspace: ws.clone(),
        query: params.query.clone().unwrap_or_default(),
        glob: None,
        limit: 40,
    };
    let sym_params = FsSymbolsParams {
        workspace: ws.clone(),
        query: params.symbol_query.clone().or_else(|| params.query.clone()),
        file: None,
        kind: None,
        limit: 60,
    };
    let effective_grep = params
        .grep
        .as_deref()
        .filter(|s| !s.is_empty())
        .or_else(|| params.query.as_deref().filter(|q| q.len() >= 3));
    let grep_params = effective_grep.map(|pat| FsGrepParams {
        workspace: ws.clone(),
        pattern: pat.to_string(),
        glob: None,
        regex: false,
        case_insensitive: false,
        context_lines: 0,
        limit: 40,
    });
    let git_params = if params.include_git {
        const XCODE_GIT: &str = "/Applications/Xcode.app/Contents/Developer/usr/bin/git";
        let git_cmd = if Path::new(XCODE_GIT).exists() {
            XCODE_GIT
        } else {
            "git"
        };
        Some(ExecRunParams {
            session_id: "_ctx".to_string(),
            cmd: git_cmd.to_string(),
            args: vec!["status".to_string(), "--porcelain".to_string()],
            cwd: Some(ws.clone()),
            env: BTreeMap::new(),
            mode: "pipe".to_string(),
            timeout_ms: 5_000,
            cache: true,
            compact: true,
            background: false,
        })
    } else {
        None
    };

    let (find_res, sym_res, grep_res, git_res) = std::thread::scope(|s| {
        let h_find = s.spawn(|| index.find(&find_params));
        let h_sym = s.spawn(|| index.symbols(&sym_params));
        let h_grep = s.spawn(|| grep_params.as_ref().map(|gp| index.grep(gp)));
        let h_git = s.spawn(|| git_params.as_ref().map(|gp| engine.exec_run(gp)));

        (
            h_find.join().unwrap(),
            h_sym.join().unwrap(),
            h_grep.join().unwrap(),
            h_git.join().unwrap(),
        )
    });

    let files = find_res.map(|r| r.matches).unwrap_or_default();
    let symbols = sym_res.map(|r| r.symbols).unwrap_or_default();
    let grep_hits = grep_res
        .and_then(|r| r.ok())
        .map(|r| r.hits)
        .unwrap_or_default();
    let git_status = git_res.and_then(|r| {
        if r.exit_code == Some(0) {
            let trimmed = r.stdout.trim();
            if trimmed.is_empty() {
                Some("clean".to_string())
            } else {
                Some(trimmed.to_string())
            }
        } else {
            None
        }
    });

    let fs_gen = index.fs_gen(&ws);
    let max_chars = params.max_tokens.saturating_mul(4).max(256);
    let mut compact = String::with_capacity(max_chars.min(16_384));
    compact.push_str(&format!("# workspace: {ws} (fs_gen={fs_gen})\n"));

    if let Some(ref gs) = git_status {
        append_bounded(&mut compact, &format!("## git status\n{gs}\n"), max_chars);
    }
    if !files.is_empty() {
        append_bounded(&mut compact, "## files\n", max_chars);
        for f in &files {
            if !append_bounded(
                &mut compact,
                &format!("  {} ({}B)\n", f.path, f.size),
                max_chars,
            ) {
                break;
            }
        }
    }
    if !symbols.is_empty() {
        append_bounded(&mut compact, "## symbols\n", max_chars);
        for sym in &symbols {
            if !append_bounded(
                &mut compact,
                &format!("  {}:{} [{}] {}\n", sym.path, sym.line, sym.kind, sym.name),
                max_chars,
            ) {
                break;
            }
        }
    }
    if !grep_hits.is_empty() {
        append_bounded(&mut compact, "## grep\n", max_chars);
        for hit in &grep_hits {
            if !append_bounded(
                &mut compact,
                &format!("  {}:{}: {}\n", hit.path, hit.line, hit.text.trim()),
                max_chars,
            ) {
                break;
            }
        }
    }

    Ok(CtxBundleResult {
        workspace: ws,
        fs_gen,
        files,
        symbols,
        grep_hits,
        git_status,
        compact_text: compact,
    })
}

fn append_bounded(buf: &mut String, chunk: &str, max_chars: usize) -> bool {
    if buf.len() + chunk.len() > max_chars {
        return false;
    }
    buf.push_str(chunk);
    true
}
