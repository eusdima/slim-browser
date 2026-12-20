use slim_term_exec::ExecEngine;
use slim_term_index::WorkspaceManager;
use slim_term_proto::{
    CtxBundleParams, CtxBundleResult, DaemonRequest, DaemonResponse, ExecRunParams, FsFindParams,
    FsGrepParams, FsSymbolsParams, default_socket_path,
};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::sync::Arc;
use std::time::Instant;

fn main() {
    ExecEngine::raise_fd_limit();

    let sock_path = parse_socket_arg().unwrap_or_else(default_socket_path);

    if let Some(parent) = Path::new(&sock_path).parent() {
        if !parent.as_os_str().is_empty() {
            if let Err(e) = std::fs::create_dir_all(parent) {
                eprintln!("slim-termd: failed to create socket dir {}: {e}", parent.display());
                std::process::exit(1);
            }
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }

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
    let _ = std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o660));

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
    if !verify_peer_uid(&stream) {
        eprintln!("slim-termd: rejected client with mismatched UID");
        return;
    }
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

        if let DaemonRequest::ProcSubscribe(p) = req {
            let cursor = p.cursor.unwrap_or(0);
            let mut disconnected = false;
            let res = engine.subscribe_job(&p.job_id, cursor, |ev| {
                match serde_json::to_string(&ev) {
                    Ok(json) => {
                        if writer.write_all(json.as_bytes()).is_err()
                            || writer.write_all(b"\n").is_err()
                            || writer.flush().is_err()
                        {
                            disconnected = true;
                            return false;
                        }
                        true
                    }
                    Err(_) => false,
                }
            });
            if let Err(e) = res {
                let resp = DaemonResponse::err(start.elapsed().as_micros() as u64, e);
                let _ = write_response(&mut writer, &resp);
            }
            if disconnected {
                break;
            }
            continue;
        }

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

#[cfg(target_os = "macos")]
fn verify_peer_uid(stream: &UnixStream) -> bool {
    use std::os::fd::AsRawFd;
    let mut cred: libc::xucred = unsafe { std::mem::zeroed() };
    let mut len = std::mem::size_of::<libc::xucred>() as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERCRED,
            (&mut cred as *mut libc::xucred).cast(),
            &mut len,
        )
    };
    if rc != 0 {
        return false;
    }
    cred.cr_uid == unsafe { libc::geteuid() }
}

#[cfg(not(target_os = "macos"))]
fn verify_peer_uid(_stream: &UnixStream) -> bool {
    true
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
        DaemonRequest::ProcSubscribe(_) => {
            DaemonResponse::err(dur(), "proc_subscribe must be handled on streaming connection")
        }
        DaemonRequest::JobsList => {
            let res = engine.jobs_list();
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::TmuxList => {
            let res = engine.tmux_list();
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::TmuxAttach {
            target,
            label,
            cols,
            rows,
        } => {
            let res = engine.tmux_attach(&target, label, cols, rows);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::TmuxSend(p) => match engine.tmux_send(&p) {
            Ok(()) => {
                let res = serde_json::json!({
                    "sent": true,
                    "target": p.target,
                    "enter": p.enter,
                });
                DaemonResponse::success(dur(), &res)
            }
            Err(e) => DaemonResponse::err(dur(), e),
        },
        DaemonRequest::SessionsList => {
            let res = engine.sessions_list();
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::SetSessionPolicy(p) => {
            let res = engine.set_session_policy(p);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::GetSessionPolicy { session_id } => {
            let res = engine.get_session_policy(&session_id);
            DaemonResponse::success(dur(), &res)
        }
        DaemonRequest::FileLease(p) => {
            let res = engine.file_lease(&p);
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
            label: None,
            agent_kind: None,
            role: None,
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

    let pinned_section = build_pinned_context(&ws, params, engine);
    if !pinned_section.is_empty() {
        append_bounded(&mut compact, &pinned_section, max_chars);
    }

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

fn build_pinned_context(ws: &str, params: &CtxBundleParams, engine: &ExecEngine) -> String {
    const MAX_PINNED_FILES: usize = 8;
    const MAX_PINNED_BYTES: usize = 4096;

    let mut merged_paths: Vec<String> = Vec::new();
    for p in &params.context_paths {
        if !p.is_empty() && !merged_paths.contains(p) {
            merged_paths.push(p.clone());
        }
    }
    if let Some(ref sid) = params.session_id {
        let policy = engine.get_session_policy(sid);
        for p in policy.context_paths {
            if !p.is_empty() && !merged_paths.contains(&p) {
                merged_paths.push(p);
            }
        }
    }
    if merged_paths.is_empty() {
        return String::new();
    }

    let mut out = String::new();
    let mut count = 0usize;
    for raw_path in &merged_paths {
        if count >= MAX_PINNED_FILES {
            break;
        }
        let p = Path::new(raw_path);
        let full = if p.is_absolute() {
            p.to_path_buf()
        } else {
            Path::new(ws).join(p)
        };
        if !full.is_file() {
            continue;
        }
        let Ok(bytes) = std::fs::read(&full) else {
            continue;
        };
        let truncated = bytes.len() > MAX_PINNED_BYTES;
        let slice = if truncated {
            &bytes[..MAX_PINNED_BYTES]
        } else {
            &bytes[..]
        };
        let text = String::from_utf8_lossy(slice);
        if count == 0 {
            out.push_str("## pinned context\n");
        }
        out.push_str(&format!("### {raw_path}\n"));
        out.push_str(&text);
        if !text.ends_with('\n') {
            out.push('\n');
        }
        if truncated {
            out.push_str("... (truncated at 4096 bytes)\n");
        }
        count += 1;
    }
    out
}

fn append_bounded(buf: &mut String, chunk: &str, max_chars: usize) -> bool {
    if buf.len() + chunk.len() > max_chars {
        return false;
    }
    buf.push_str(chunk);
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use slim_term_proto::ProcSubscribeParams;

    #[test]
    fn socket_permissions_0660_peercred_and_live_ndjson_subscribe() {
        let sock_path = std::env::temp_dir().join(format!(
            "slim_termd_test_{}_{}.sock",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let _ = std::fs::remove_file(&sock_path);

        let listener = UnixListener::bind(&sock_path).expect("bind test socket");
        std::fs::set_permissions(&sock_path, std::fs::Permissions::from_mode(0o660))
            .expect("chmod 0660");

        let mode = std::fs::metadata(&sock_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o660, "expected socket permissions 0660, got {:o}", mode);

        let index = Arc::new(WorkspaceManager::new());
        let engine = Arc::new(ExecEngine::new(Arc::clone(&index)));
        let sock_str = sock_path.to_string_lossy().into_owned();

        let srv_idx = Arc::clone(&index);
        let srv_eng = Arc::clone(&engine);
        let srv_sock = sock_str.clone();
        let server_thread = std::thread::spawn(move || {
            if let Ok((stream, _)) = listener.accept() {
                assert!(verify_peer_uid(&stream), "LOCAL_PEERCRED should accept same UID");
                handle_client(stream, &srv_idx, &srv_eng, &srv_sock);
            }
        });

        let mut client = UnixStream::connect(&sock_path).expect("connect to test socket");
        let mut reader = BufReader::new(client.try_clone().unwrap());

        // 1. Spawn a background job that emits a chunk + prompt + exits
        let run_req = DaemonRequest::ExecRun(ExecRunParams {
            session_id: "ndjson-s1".to_string(),
            cmd: "/bin/sh".to_string(),
            args: vec![
                "-c".to_string(),
                "echo hello_stream; printf 'Confirm? [y/N] '; sleep 0.1; exit 0".to_string(),
            ],
            cwd: None,
            env: BTreeMap::new(),
            mode: "pipe".to_string(),
            timeout_ms: 5_000,
            cache: false,
            compact: false,
            background: true,
            label: Some("stream-job".to_string()),
            agent_kind: Some("shell".to_string()),
            role: Some("tester".to_string()),
        });
        writeln!(client, "{}", serde_json::to_string(&run_req).unwrap()).unwrap();
        client.flush().unwrap();

        let mut resp_line = String::new();
        reader.read_line(&mut resp_line).unwrap();
        let resp: DaemonResponse = serde_json::from_str(&resp_line).unwrap();
        assert!(resp.ok);
        let job_id = resp.data.unwrap()["job_id"].as_str().unwrap().to_string();

        // 2. Subscribe over NDJSON stream
        let sub_req = DaemonRequest::ProcSubscribe(ProcSubscribeParams {
            job_id: job_id.clone(),
            cursor: Some(0),
        });
        writeln!(client, "{}", serde_json::to_string(&sub_req).unwrap()).unwrap();
        client.flush().unwrap();

        let mut saw_chunk = false;
        let mut saw_prompt = false;
        let saw_exit_code = loop {
            resp_line.clear();
            let n = reader.read_line(&mut resp_line).unwrap();
            assert!(n > 0, "unexpected EOF before exit event");
            let v: serde_json::Value = serde_json::from_str(resp_line.trim()).unwrap();
            match v["event"].as_str() {
                Some("chunk") => {
                    if v["data"].as_str().unwrap_or("").contains("hello_stream") {
                        saw_chunk = true;
                    }
                }
                Some("prompt_detected") => {
                    saw_prompt = true;
                }
                Some("exit") => {
                    assert!(v["duration_us"].as_u64().is_some());
                    break v["code"].as_i64();
                }
                other => panic!("unexpected stream event: {other:?}"),
            }
        };
        assert!(saw_chunk, "expected chunk event with hello_stream");
        assert!(saw_prompt, "expected prompt_detected event");
        assert_eq!(saw_exit_code, Some(0));

        drop(reader);
        drop(client);
        let _ = server_thread.join();
        let _ = std::fs::remove_file(&sock_path);
    }
}
