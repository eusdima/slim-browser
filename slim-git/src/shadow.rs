use crate::repo::{read_head, resolve_common_dir, resolve_git_dir, resolve_ref, run_git, run_git_env};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SnapshotInfo {
    pub ref_name: String,
    pub sha: String,
    pub short_sha: String,
    pub tree_sha: String,
    pub message: String,
    pub duration_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PeerConfig {
    pub name: String,
    pub addr: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PeersFile {
    peers: Vec<PeerConfig>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SyncResult {
    pub peer: String,
    pub direction: String,
    pub ref_name: String,
    pub sha: String,
    pub bytes_transferred: usize,
    pub duration_ms: u64,
    pub up_to_date: bool,
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

fn unique_tmp_path(dir: &Path, prefix: &str, ext: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    dir.join(format!("{prefix}-{pid}-{nanos}-{seq}{ext}"))
}

/// Returns a git-ref-safe local hostname.
pub fn local_hostname() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    let raw = if rc == 0 {
        let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        String::from_utf8_lossy(&buf[..end]).to_string()
    } else {
        "local".to_string()
    };
    let clean: String = raw
        .split('.')
        .next()
        .unwrap_or("local")
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect();
    if clean.is_empty() {
        "local".to_string()
    } else {
        clean
    }
}

/// Creates a zero-pollution shadow snapshot on `refs/slim/wip/<host>` without touching
/// the user's real `HEAD`, real `.git/index`, or real branch.
pub fn create_shadow_snapshot(root: &Path, message: Option<&str>) -> Result<SnapshotInfo, String> {
    let t0 = Instant::now();
    let git_dir = resolve_git_dir(root)?;
    let real_index = git_dir.join("index");
    let tmp_index = unique_tmp_path(&git_dir, "slim-tmp-index", "");
    let _guard = TempFileGuard(tmp_index.clone());

    if real_index.is_file() {
        fs::copy(&real_index, &tmp_index)
            .map_err(|e| format!("failed to copy index to temp: {e}"))?;
    }

    let tmp_index_str = tmp_index
        .to_str()
        .ok_or_else(|| "non-utf8 temp index path".to_string())?;
    let env = [("GIT_INDEX_FILE", tmp_index_str)];

    // Stage all working tree changes (including untracked files) into the TEMP index only
    run_git_env(root, &["add", "-A"], &env)?;
    let tree_sha = run_git_env(root, &["write-tree"], &env)?.trim().to_string();

    let host = local_hostname();
    let ref_name = format!("refs/slim/wip/{host}");

    // Parent on previous shadow snapshot if present, otherwise on HEAD
    let parent_sha = match resolve_ref(&git_dir, &ref_name)? {
        Some(sha) if !sha.is_empty() => Some(sha),
        _ => {
            let head = read_head(root)?;
            if head.sha.is_empty() {
                None
            } else {
                Some(head.sha)
            }
        }
    };

    let msg = message
        .filter(|m| !m.trim().is_empty())
        .map(|m| m.to_string())
        .unwrap_or_else(|| format!("slim-git shadow snapshot ({host})"));

    let commit_sha = if let Some(ref parent) = parent_sha {
        run_git(root, &["commit-tree", &tree_sha, "-p", parent, "-m", &msg])?
            .trim()
            .to_string()
    } else {
        run_git(root, &["commit-tree", &tree_sha, "-m", &msg])?
            .trim()
            .to_string()
    };

    run_git(root, &["update-ref", &ref_name, &commit_sha])?;

    let short_sha = if commit_sha.len() >= 7 {
        commit_sha[..7].to_string()
    } else {
        commit_sha.clone()
    };

    Ok(SnapshotInfo {
        ref_name,
        sha: commit_sha,
        short_sha,
        tree_sha,
        message: msg,
        duration_ms: t0.elapsed().as_millis() as u64,
    })
}

/// Restores working tree files from `ref_or_sha` without moving `HEAD` or polluting the real index.
pub fn restore_snapshot(root: &Path, ref_or_sha: &str) -> Result<String, String> {
    // Verify ref/sha exists first
    let resolved = run_git(root, &["rev-parse", "--verify", ref_or_sha])?
        .trim()
        .to_string();
    let source_arg = format!("--source={resolved}");
    run_git(root, &["restore", &source_arg, "--worktree", "."])?;
    Ok(resolved)
}

// ---------------------------------------------------------------------------
// Peer Registry (.git/slim-peers.json)
// ---------------------------------------------------------------------------

fn peers_file_path(root: &Path) -> Result<PathBuf, String> {
    let git_dir = resolve_git_dir(root)?;
    let common_dir = resolve_common_dir(&git_dir);
    Ok(common_dir.join("slim-peers.json"))
}

fn load_peers_file(root: &Path) -> Result<PeersFile, String> {
    let path = peers_file_path(root)?;
    match fs::read_to_string(&path) {
        Ok(s) => serde_json::from_str(&s).map_err(|e| format!("invalid slim-peers.json: {e}")),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(PeersFile::default()),
        Err(e) => Err(format!("failed to read slim-peers.json: {e}")),
    }
}

fn save_peers_file(root: &Path, pf: &PeersFile) -> Result<(), String> {
    let path = peers_file_path(root)?;
    let json = serde_json::to_string_pretty(pf)
        .map_err(|e| format!("failed to serialize peers: {e}"))?;
    fs::write(&path, json).map_err(|e| format!("failed to write slim-peers.json: {e}"))
}

pub fn add_peer(root: &Path, name: &str, addr: &str) -> Result<PeerConfig, String> {
    if name.trim().is_empty() || addr.trim().is_empty() {
        return Err("peer name and address must be non-empty".to_string());
    }
    let mut pf = load_peers_file(root)?;
    pf.peers.retain(|p| p.name != name);
    let peer = PeerConfig {
        name: name.to_string(),
        addr: addr.to_string(),
    };
    pf.peers.push(peer.clone());
    save_peers_file(root, &pf)?;
    Ok(peer)
}

pub fn list_peers(root: &Path) -> Result<Vec<PeerConfig>, String> {
    Ok(load_peers_file(root)?.peers)
}

pub fn remove_peer(root: &Path, name: &str) -> Result<bool, String> {
    let mut pf = load_peers_file(root)?;
    let before = pf.peers.len();
    pf.peers.retain(|p| p.name != name);
    let removed = pf.peers.len() < before;
    if removed {
        save_peers_file(root, &pf)?;
    }
    Ok(removed)
}

fn resolve_peer_addr(root: &Path, peer_or_addr: &str) -> Result<(String, String), String> {
    let peers = list_peers(root)?;
    if let Some(found) = peers.into_iter().find(|p| p.name == peer_or_addr) {
        return Ok((found.name, found.addr));
    }
    if peer_or_addr.contains(':') || peer_or_addr.starts_with("ssh://") {
        let name = peer_or_addr
            .trim_start_matches("ssh://")
            .split([':', '/'])
            .next()
            .unwrap_or("peer")
            .to_string();
        return Ok((name, peer_or_addr.to_string()));
    }
    Err(format!(
        "unknown peer '{peer_or_addr}' (register with `slim-git peer add <name> <host:port|ssh://...>`) "
    ))
}

// ---------------------------------------------------------------------------
// Built-in Lightweight TCP Delta Sync Server
// ---------------------------------------------------------------------------

/// Starts the TCP sync server on `0.0.0.0:<port>`.
pub fn serve(root: &Path, port: u16) -> Result<(), String> {
    let listener = TcpListener::bind(("0.0.0.0", port))
        .map_err(|e| format!("failed to bind port {port}: {e}"))?;
    eprintln!(
        "slim-git sync server listening on 0.0.0.0:{port} for repo {}",
        root.display()
    );
    serve_listener(root, listener)
}

/// Serves incoming TCP sync connections on an already-bound `TcpListener` (useful for tests).
pub fn serve_listener(root: &Path, listener: TcpListener) -> Result<(), String> {
    let root = root.to_path_buf();
    for stream in listener.incoming() {
        match stream {
            Ok(s) => {
                let repo_root = root.clone();
                std::thread::spawn(move || {
                    if let Err(e) = handle_client(&repo_root, s) {
                        eprintln!("slim-git serve client error: {e}");
                    }
                });
            }
            Err(e) => {
                eprintln!("slim-git serve accept error: {e}");
            }
        }
    }
    Ok(())
}

fn find_latest_wip_ref(root: &Path) -> Result<Option<(String, String)>, String> {
    let git_dir = resolve_git_dir(root)?;
    let preferred = format!("refs/slim/wip/{}", local_hostname());
    if let Some(sha) = resolve_ref(&git_dir, &preferred)? {
        return Ok(Some((preferred, sha)));
    }
    let out = run_git(
        root,
        &[
            "for-each-ref",
            "--sort=-committerdate",
            "--format=%(refname) %(objectname)",
            "refs/slim/wip",
        ],
    )?;
    if let Some(line) = out.lines().next()
        && let Some((r, sha)) = line.split_once(' ')
    {
        return Ok(Some((r.to_string(), sha.to_string())));
    }
    Ok(None)
}

fn create_bundle_bytes(root: &Path, ref_name: &str, have_sha: Option<&str>) -> Result<Vec<u8>, String> {
    let git_dir = resolve_git_dir(root)?;
    let bundle_path = unique_tmp_path(&git_dir, "slim-bundle", ".bundle");
    let _guard = TempFileGuard(bundle_path.clone());
    let bundle_str = bundle_path
        .to_str()
        .ok_or_else(|| "non-utf8 bundle path".to_string())?;

    let mut created = false;
    if let Some(have) = have_sha
        && !have.is_empty()
        && have != "-"
    {
        // Try incremental range `have..ref_name` if `have` exists locally
        let range = format!("{have}..{ref_name}");
        if run_git(root, &["bundle", "create", bundle_str, &range]).is_ok() {
            created = true;
        }
    }
    if !created {
        run_git(root, &["bundle", "create", bundle_str, ref_name])?;
    }

    fs::read(&bundle_path).map_err(|e| format!("failed to read bundle: {e}"))
}

fn handle_client(root: &Path, stream: TcpStream) -> Result<(), String> {
    let mut reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|e| format!("failed to clone tcp stream: {e}"))?,
    );
    let mut writer = stream;

    loop {
        let mut header = String::new();
        let n = reader
            .read_line(&mut header)
            .map_err(|e| format!("tcp read error: {e}"))?;
        if n == 0 {
            break;
        }
        let line = header.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        match parts.as_slice() {
            ["GET_REF", ref_name] => {
                let git_dir = resolve_git_dir(root)?;
                match resolve_ref(&git_dir, ref_name)? {
                    Some(sha) => {
                        let _ = writeln!(writer, "OK {sha}");
                    }
                    None => {
                        let _ = writeln!(writer, "NONE");
                    }
                }
                let _ = writer.flush();
            }
            ["PUSH_BUNDLE", from_host, ref_name, len_str] => {
                let len: usize = len_str
                    .parse()
                    .map_err(|_| format!("invalid bundle length: {len_str}"))?;
                let mut buf = vec![0u8; len];
                reader
                    .read_exact(&mut buf)
                    .map_err(|e| format!("failed to read bundle payload ({len} bytes): {e}"))?;

                let git_dir = resolve_git_dir(root)?;
                let tmp_bundle = unique_tmp_path(&git_dir, "slim-recv", ".bundle");
                let _guard = TempFileGuard(tmp_bundle.clone());
                fs::write(&tmp_bundle, &buf)
                    .map_err(|e| format!("failed to write temp bundle: {e}"))?;

                let bundle_str = tmp_bundle
                    .to_str()
                    .ok_or_else(|| "non-utf8 bundle path".to_string())?;
                let target_ref = format!("refs/slim/peers/{from_host}");
                let refspec = format!("+{ref_name}:{target_ref}");

                match run_git(root, &["fetch", "--quiet", bundle_str, &refspec]) {
                    Ok(_) => {
                        let new_sha = resolve_ref(&git_dir, &target_ref)?.unwrap_or_default();
                        let _ = writeln!(writer, "OK {new_sha}");
                    }
                    Err(e) => {
                        let clean_err = e.replace('\n', " ");
                        let _ = writeln!(writer, "ERR {clean_err}");
                    }
                }
                let _ = writer.flush();
            }
            ["PULL_BUNDLE", req_ref, have_sha] => {
                let git_dir = resolve_git_dir(root)?;
                let resolved = if *req_ref == "LATEST" {
                    find_latest_wip_ref(root)?
                } else {
                    resolve_ref(&git_dir, req_ref)?.map(|sha| ((*req_ref).to_string(), sha))
                };

                let Some((actual_ref, current_sha)) = resolved else {
                    let _ = writeln!(writer, "NONE");
                    let _ = writer.flush();
                    continue;
                };

                if *have_sha != "-" && *have_sha == current_sha {
                    let _ = writeln!(writer, "UP_TO_DATE {current_sha}");
                    let _ = writer.flush();
                    continue;
                }

                let have_opt = if *have_sha == "-" {
                    None
                } else {
                    Some(*have_sha)
                };

                match create_bundle_bytes(root, &actual_ref, have_opt) {
                    Ok(bytes) => {
                        let _ = writeln!(writer, "OK {actual_ref} {current_sha} {}", bytes.len());
                        let _ = writer.write_all(&bytes);
                    }
                    Err(e) => {
                        let clean_err = e.replace('\n', " ");
                        let _ = writeln!(writer, "ERR {clean_err}");
                    }
                }
                let _ = writer.flush();
            }
            _ => {
                let _ = writeln!(writer, "ERR unknown command");
                let _ = writer.flush();
            }
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Client Sync Push / Pull / Diff / Apply
// ---------------------------------------------------------------------------

fn parse_ssh_addr(addr: &str) -> Result<(String, String), String> {
    let rest = addr
        .strip_prefix("ssh://")
        .ok_or_else(|| format!("not an ssh:// address: {addr}"))?;
    let (host, path) = rest
        .split_once('/')
        .ok_or_else(|| format!("ssh:// address must include remote repo path: {addr}"))?;
    Ok((host.to_string(), format!("/{path}")))
}

/// Creates a fresh shadow snapshot and pushes only the delta bundle directly to `peer` (NO `git push`!).
pub fn sync_push(root: &Path, peer_or_addr: &str) -> Result<SyncResult, String> {
    let t0 = Instant::now();
    let (peer_name, addr) = resolve_peer_addr(root, peer_or_addr)?;
    let snap = create_shadow_snapshot(root, None)?;
    let host = local_hostname();

    if addr.starts_with("ssh://") {
        let (ssh_host, remote_path) = parse_ssh_addr(&addr)?;
        let bundle_bytes = create_bundle_bytes(root, &snap.ref_name, None)?;
        let remote_cmd = format!(
            "tmp=$(mktemp /tmp/slim-bundle.XXXXXX.bundle) && cat > \"$tmp\" && git -C '{}' fetch --quiet \"$tmp\" '+{}:refs/slim/peers/{}' && rm -f \"$tmp\"",
            remote_path.replace('\'', "'\\''"),
            snap.ref_name,
            host
        );
        let mut child = Command::new("ssh")
            .args([&ssh_host, &remote_cmd])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("failed to spawn ssh: {e}"))?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin
                .write_all(&bundle_bytes)
                .map_err(|e| format!("failed to stream bundle over ssh: {e}"))?;
        }
        let out = child
            .wait_with_output()
            .map_err(|e| format!("ssh wait failed: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "ssh sync_push failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        return Ok(SyncResult {
            peer: peer_name,
            direction: "push".to_string(),
            ref_name: snap.ref_name,
            sha: snap.sha,
            bytes_transferred: bundle_bytes.len(),
            duration_ms: t0.elapsed().as_millis() as u64,
            up_to_date: false,
        });
    }

    // Direct TCP sync
    let mut stream = TcpStream::connect(&addr)
        .map_err(|e| format!("failed to connect to peer {peer_name} ({addr}): {e}"))?;
    let mut reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|e| format!("tcp clone error: {e}"))?,
    );

    let peer_target_ref = format!("refs/slim/peers/{host}");
    writeln!(stream, "GET_REF {peer_target_ref}")
        .map_err(|e| format!("tcp write error: {e}"))?;
    stream.flush().map_err(|e| format!("tcp flush error: {e}"))?;

    let mut resp = String::new();
    reader
        .read_line(&mut resp)
        .map_err(|e| format!("tcp read error: {e}"))?;
    let have_sha = resp
        .trim()
        .strip_prefix("OK ")
        .map(|s| s.trim().to_string());

    if have_sha.as_deref() == Some(snap.sha.as_str()) {
        return Ok(SyncResult {
            peer: peer_name,
            direction: "push".to_string(),
            ref_name: snap.ref_name,
            sha: snap.sha,
            bytes_transferred: 0,
            duration_ms: t0.elapsed().as_millis() as u64,
            up_to_date: true,
        });
    }

    let bundle_bytes = create_bundle_bytes(root, &snap.ref_name, have_sha.as_deref())?;
    writeln!(
        stream,
        "PUSH_BUNDLE {host} {} {}",
        snap.ref_name,
        bundle_bytes.len()
    )
    .map_err(|e| format!("tcp write error: {e}"))?;
    stream
        .write_all(&bundle_bytes)
        .map_err(|e| format!("tcp bundle write error: {e}"))?;
    stream.flush().map_err(|e| format!("tcp flush error: {e}"))?;

    resp.clear();
    reader
        .read_line(&mut resp)
        .map_err(|e| format!("tcp read error: {e}"))?;
    let trimmed = resp.trim();
    if !trimmed.starts_with("OK") {
        return Err(format!("peer rejected push: {trimmed}"));
    }

    Ok(SyncResult {
        peer: peer_name,
        direction: "push".to_string(),
        ref_name: snap.ref_name,
        sha: snap.sha,
        bytes_transferred: bundle_bytes.len(),
        duration_ms: t0.elapsed().as_millis() as u64,
        up_to_date: false,
    })
}

/// Pulls the peer's latest shadow ref (`refs/slim/wip/*`) into local `refs/slim/peers/<peer>`.
pub fn sync_pull(root: &Path, peer_or_addr: &str) -> Result<SyncResult, String> {
    let t0 = Instant::now();
    let (peer_name, addr) = resolve_peer_addr(root, peer_or_addr)?;
    let git_dir = resolve_git_dir(root)?;
    let local_peer_ref = format!("refs/slim/peers/{peer_name}");
    let have_sha = resolve_ref(&git_dir, &local_peer_ref)?;

    if addr.starts_with("ssh://") {
        let (ssh_host, remote_path) = parse_ssh_addr(&addr)?;
        let remote_cmd = format!(
            "ref=$(git -C '{p}' for-each-ref --sort=-committerdate --count=1 --format='%(refname)' refs/slim/wip) && [ -n \"$ref\" ] && git -C '{p}' bundle create - \"$ref\"",
            p = remote_path.replace('\'', "'\\''")
        );
        let out = Command::new("ssh")
            .args([&ssh_host, &remote_cmd])
            .output()
            .map_err(|e| format!("failed to spawn ssh: {e}"))?;
        if !out.status.success() || out.stdout.is_empty() {
            return Err(format!(
                "ssh sync_pull failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        let tmp_bundle = unique_tmp_path(&git_dir, "slim-ssh-pull", ".bundle");
        let _guard = TempFileGuard(tmp_bundle.clone());
        fs::write(&tmp_bundle, &out.stdout)
            .map_err(|e| format!("failed to write temp bundle: {e}"))?;
        let bundle_str = tmp_bundle
            .to_str()
            .ok_or_else(|| "non-utf8 bundle path".to_string())?;
        let refspec = format!("+refs/slim/wip/*:{local_peer_ref}");
        run_git(root, &["fetch", "--quiet", bundle_str, &refspec])?;
        let sha = resolve_ref(&git_dir, &local_peer_ref)?.unwrap_or_default();
        return Ok(SyncResult {
            peer: peer_name,
            direction: "pull".to_string(),
            ref_name: local_peer_ref,
            sha,
            bytes_transferred: out.stdout.len(),
            duration_ms: t0.elapsed().as_millis() as u64,
            up_to_date: false,
        });
    }

    // Direct TCP pull
    let mut stream = TcpStream::connect(&addr)
        .map_err(|e| format!("failed to connect to peer {peer_name} ({addr}): {e}"))?;
    let mut reader = BufReader::new(
        stream
            .try_clone()
            .map_err(|e| format!("tcp clone error: {e}"))?,
    );

    let have_arg = have_sha.as_deref().unwrap_or("-");
    writeln!(stream, "PULL_BUNDLE LATEST {have_arg}")
        .map_err(|e| format!("tcp write error: {e}"))?;
    stream.flush().map_err(|e| format!("tcp flush error: {e}"))?;

    let mut resp = String::new();
    reader
        .read_line(&mut resp)
        .map_err(|e| format!("tcp read error: {e}"))?;
    let trimmed = resp.trim();

    if trimmed == "NONE" {
        return Err(format!("peer {peer_name} has no shadow snapshots yet"));
    }
    if let Some(sha) = trimmed.strip_prefix("UP_TO_DATE ") {
        return Ok(SyncResult {
            peer: peer_name,
            direction: "pull".to_string(),
            ref_name: local_peer_ref,
            sha: sha.trim().to_string(),
            bytes_transferred: 0,
            duration_ms: t0.elapsed().as_millis() as u64,
            up_to_date: true,
        });
    }

    let parts: Vec<&str> = trimmed.split_whitespace().collect();
    if parts.len() != 4 || parts[0] != "OK" {
        return Err(format!("peer pull error: {trimmed}"));
    }
    let remote_ref = parts[1];
    let remote_sha = parts[2].to_string();
    let len: usize = parts[3]
        .parse()
        .map_err(|_| format!("invalid bundle length from peer: {}", parts[3]))?;

    let mut buf = vec![0u8; len];
    reader
        .read_exact(&mut buf)
        .map_err(|e| format!("failed to read pull bundle ({len} bytes): {e}"))?;

    let tmp_bundle = unique_tmp_path(&git_dir, "slim-pull", ".bundle");
    let _guard = TempFileGuard(tmp_bundle.clone());
    fs::write(&tmp_bundle, &buf).map_err(|e| format!("failed to write temp bundle: {e}"))?;

    let bundle_str = tmp_bundle
        .to_str()
        .ok_or_else(|| "non-utf8 bundle path".to_string())?;
    let refspec = format!("+{remote_ref}:{local_peer_ref}");
    run_git(root, &["fetch", "--quiet", bundle_str, &refspec])?;

    Ok(SyncResult {
        peer: peer_name,
        direction: "pull".to_string(),
        ref_name: local_peer_ref,
        sha: remote_sha,
        bytes_transferred: len,
        duration_ms: t0.elapsed().as_millis() as u64,
        up_to_date: false,
    })
}

/// Shows diff between current HEAD and a peer's synced shadow ref (`refs/slim/peers/<peer>`).
pub fn diff_peer(root: &Path, peer_name: &str, max_chars: Option<usize>) -> Result<String, String> {
    let peer_ref = format!("refs/slim/peers/{peer_name}");
    let git_dir = resolve_git_dir(root)?;
    if resolve_ref(&git_dir, &peer_ref)?.is_none() {
        return Err(format!(
            "no synced ref for peer '{peer_name}' (run `slim-git sync pull {peer_name}` first)"
        ));
    }
    let range = format!("HEAD..{peer_ref}");
    crate::repo::git_diff(root, Some(&range), max_chars)
}

/// Applies a peer's synced shadow ref (`refs/slim/peers/<peer>`) cleanly onto the working tree.
pub fn apply_peer(root: &Path, peer_name: &str) -> Result<String, String> {
    let peer_ref = format!("refs/slim/peers/{peer_name}");
    let git_dir = resolve_git_dir(root)?;
    if resolve_ref(&git_dir, &peer_ref)?.is_none() {
        return Err(format!(
            "no synced ref for peer '{peer_name}' (run `slim-git sync pull {peer_name}` first)"
        ));
    }
    restore_snapshot(root, &peer_ref)
}
